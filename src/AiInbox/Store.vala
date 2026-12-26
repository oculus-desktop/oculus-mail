/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// Everything the AI Inbox keeps, in one SQLite database in Mail's own data folder
public class Mail.AiInbox.Store : Object {
    // How many ratings are kept, and how many notes nothing asked for in the last week are not
    private const int MAX_FEEDBACK = 2000;

    private Sqlite.Database db;

    public Store (string path) throws Error {
        DirUtils.create_with_parents (Path.get_dirname (path), 0700);
        if (Sqlite.Database.open (path, out db) != Sqlite.OK) {
            throw new IOError.FAILED ("Could not open %s: %s", path, db.errmsg ());
        }
        FileUtils.chmod (path, 0600);
        db.busy_timeout (2000);
        exec ("""
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS todos (id TEXT PRIMARY KEY, position INTEGER NOT NULL, subject TEXT NOT NULL,
                summary TEXT NOT NULL, refs TEXT NOT NULL, reminded INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS topics (position INTEGER PRIMARY KEY, icon TEXT NOT NULL, subject TEXT NOT NULL,
                summary TEXT NOT NULL, refs TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS notes (hash TEXT PRIMARY KEY, gist TEXT NOT NULL, asks TEXT NOT NULL,
                deadline TEXT NOT NULL, used INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS screened (hash TEXT PRIMARY KEY, wanted INTEGER NOT NULL, used INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS done (id TEXT PRIMARY KEY, subject TEXT NOT NULL, summary TEXT NOT NULL,
                refs TEXT NOT NULL, expires INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS feedback (todo TEXT PRIMARY KEY, subject TEXT NOT NULL, summary TEXT NOT NULL,
                sender TEXT NOT NULL, rating INTEGER NOT NULL, created INTEGER NOT NULL);
            CREATE VIRTUAL TABLE IF NOT EXISTS feedback_words USING fts5 (todo UNINDEXED, subject, summary, sender);
        """);
    }

    private void exec (string sql) throws Error {
        string message;
        if (db.exec (sql, null, out message) != Sqlite.OK) {
            throw new IOError.FAILED ("AI Inbox database: %s", message);
        }
    }

    // A statement with its ? places filled with `values`, in order
    private Sqlite.Statement prepare (string sql, string[] values = {}) throws Error {
        Sqlite.Statement statement;
        if (db.prepare_v2 (sql, -1, out statement) != Sqlite.OK) {
            throw new IOError.FAILED ("AI Inbox database: %s", db.errmsg ());
        }
        for (int i = 0; i < values.length; i++) {
            statement.bind_text (i + 1, values[i]);
        }
        return statement;
    }

    private void run (string sql, string[] values = {}) throws Error {
        var statement = prepare (sql, values);
        if (statement.step () != Sqlite.DONE) {
            throw new IOError.FAILED ("AI Inbox database: %s", db.errmsg ());
        }
    }

    public string get_meta (string key) throws Error {
        var statement = prepare ("SELECT value FROM meta WHERE key = ?", { key });
        return statement.step () == Sqlite.ROW ? statement.column_text (0) : "";
    }

    public void set_meta (string key, string value) throws Error {
        run ("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", { key, value });
    }

    private Todo read_todo (Sqlite.Statement statement) {
        var todo = new Todo ();
        todo.id = statement.column_text (0);
        todo.subject = statement.column_text (1);
        todo.summary = statement.column_text (2);
        todo.refs = MessageRef.list_from_json (statement.column_text (3));
        todo.reminded = statement.column_int (4) != 0;
        todo.rating = statement.column_int (5);
        return todo;
    }

    // Reminders, or the suggestions of the last run, each in their order
    public GenericArray<Todo> todos (bool reminded) throws Error {
        var statement = prepare (
            "SELECT t.id, t.subject, t.summary, t.refs, t.reminded, IFNULL(f.rating, 0) FROM todos t "
            + "LEFT JOIN feedback f ON f.todo = t.id WHERE t.reminded = ? ORDER BY t.position", { reminded ? "1" : "0" });
        var todos = new GenericArray<Todo> ();
        while (statement.step () == Sqlite.ROW) {
            todos.add (read_todo (statement));
        }
        return todos;
    }

    public Todo? todo (string id) throws Error {
        var statement = prepare (
            "SELECT t.id, t.subject, t.summary, t.refs, t.reminded, IFNULL(f.rating, 0) FROM todos t "
            + "LEFT JOIN feedback f ON f.todo = t.id WHERE t.id = ?", { id });
        return statement.step () == Sqlite.ROW ? read_todo (statement) : null;
    }

    public GenericArray<Topic> topics () throws Error {
        var statement = prepare ("SELECT icon, subject, summary, refs FROM topics ORDER BY position");
        var topics = new GenericArray<Topic> ();
        while (statement.step () == Sqlite.ROW) {
            var topic = new Topic ();
            topic.icon = statement.column_text (0);
            topic.subject = statement.column_text (1);
            topic.summary = statement.column_text (2);
            topic.refs = MessageRef.list_from_json (statement.column_text (3));
            topics.add (topic);
        }
        return topics;
    }

    // Replaces the suggestions and topics with those of a new run. Reminders stay as they are.
    public void set_digest (GenericArray<Todo> todos, GenericArray<Topic> topics, int64 now) throws Error {
        exec ("BEGIN");
        try {
            run ("DELETE FROM todos WHERE reminded = 0");
            for (int i = 0; i < todos.length; i++) {
                run ("INSERT OR IGNORE INTO todos (id, position, subject, summary, refs) VALUES (?, ?, ?, ?, ?)",
                     { todos[i].id, i.to_string (), todos[i].subject, todos[i].summary, MessageRef.list_to_json (todos[i].refs) });
            }
            run ("DELETE FROM topics");
            for (int i = 0; i < topics.length; i++) {
                run ("INSERT INTO topics (position, icon, subject, summary, refs) VALUES (?, ?, ?, ?, ?)",
                     { i.to_string (), topics[i].icon, topics[i].subject, topics[i].summary, MessageRef.list_to_json (topics[i].refs) });
            }
            set_meta ("generated", now.to_string ());
            exec ("COMMIT");
        } catch (Error e) {
            exec ("ROLLBACK");
            throw e;
        }
    }

    public int64 generated () throws Error {
        return int64.parse (get_meta ("generated"));
    }

    // "Remind me": kept until it is done, whatever later runs find
    public void remind (string id, int64 now) throws Error {
        run ("UPDATE todos SET reminded = 1, position = ? WHERE id = ?", { now.to_string (), id });
    }

    // Takes the to-do off the page and remembers it until all its messages are a week old
    public void mark_done (string id) throws Error {
        var item = todo (id);
        if (item == null) {
            return;
        }
        run ("INSERT OR REPLACE INTO done (id, subject, summary, refs, expires) VALUES (?, ?, ?, ?, ?)",
             { id, item.subject, item.summary, MessageRef.list_to_json (item.refs), (MessageRef.newest (item.refs) + WINDOW).to_string () });
        run ("DELETE FROM todos WHERE id = ?", { id });
    }

    public GenericArray<Todo> done (int64 now) throws Error {
        run ("DELETE FROM done WHERE expires <= CAST(? AS INTEGER)", { now.to_string () });
        var statement = prepare ("SELECT id, subject, summary, refs FROM done ORDER BY expires DESC");
        var done = new GenericArray<Todo> ();
        while (statement.step () == Sqlite.ROW) {
            var item = new Todo ();
            item.id = statement.column_text (0);
            item.subject = statement.column_text (1);
            item.summary = statement.column_text (2);
            item.refs = MessageRef.list_from_json (statement.column_text (3));
            done.add (item);
        }
        return done;
    }

    // 1 helpful, -1 not helpful, 0 takes the rating back. It outlives the to-do and its mail.
    public void rate (string id, int rating, int64 now) throws Error {
        var item = todo (id);
        run ("DELETE FROM feedback WHERE todo = ?", { id });
        run ("DELETE FROM feedback_words WHERE todo = ?", { id });
        if (item == null || rating == 0) {
            return;
        }
        var sender = item.refs.length > 0 ? item.refs[0].from : "";
        run ("INSERT INTO feedback (todo, subject, summary, sender, rating, created) VALUES (?, ?, ?, ?, ?, ?)",
             { id, item.subject, item.summary, sender, rating.to_string (), now.to_string () });
        run ("INSERT INTO feedback_words (todo, subject, summary, sender) VALUES (?, ?, ?, ?)",
             { id, item.subject, item.summary, sender });
        run ("DELETE FROM feedback WHERE todo NOT IN (SELECT todo FROM feedback ORDER BY created DESC LIMIT " + MAX_FEEDBACK.to_string () + ")");
        run ("DELETE FROM feedback_words WHERE todo NOT IN (SELECT todo FROM feedback)");
    }

    // The ratings whose to-do is most like `text` (the senders and subjects about to be summed up), at most `limit` of one kind
    public GenericArray<Todo> ratings_like (string text, int rating, int limit) throws Error {
        var terms = new GenericSet<string> (str_hash, str_equal);
        var query = new StringBuilder ();
        var words = Pipeline.words (text);
        foreach (var word in words.data) {
            if (!terms.contains (word) && terms.length < 200) {
                terms.add (word);
                query.append (query.len > 0 ? " OR " : "").append_printf ("\"%s\"", word);
            }
        }

        var found = new GenericArray<Todo> ();
        var seen = new GenericSet<string> (str_hash, str_equal);
        var sql = "SELECT f.todo, f.subject, f.summary, f.sender FROM feedback f ";
        var statements = new GenericArray<string> ();
        if (query.len > 0) {
            statements.add (sql + "JOIN feedback_words w ON w.todo = f.todo WHERE feedback_words MATCH ? AND f.rating = ? "
                            + "ORDER BY bm25(feedback_words), f.created DESC LIMIT " + limit.to_string ());
        }
        // Then the latest ones, so what the person said last counts even for a subject never seen before
        statements.add (sql + "WHERE f.rating = ? ORDER BY f.created DESC LIMIT " + limit.to_string ());
        foreach (var statement_sql in statements.data) {
            string[] values = {};
            if ("MATCH" in statement_sql) {
                values += query.str;
            }
            values += rating.to_string ();
            var statement = prepare (statement_sql, values);
            while (statement.step () == Sqlite.ROW && found.length < limit) {
                if (seen.contains (statement.column_text (0))) {
                    continue;
                }
                seen.add (statement.column_text (0));
                var item = new Todo ();
                item.subject = statement.column_text (1);
                item.summary = statement.column_text (2);
                var message = new MessageRef ();
                message.from = statement.column_text (3);
                item.refs.add (message);
                item.rating = rating;
                found.add (item);
            }
        }
        return found;
    }

    public Note? note (string hash, int64 now) throws Error {
        var statement = prepare ("SELECT gist, asks, deadline FROM notes WHERE hash = ?", { hash });
        if (statement.step () != Sqlite.ROW) {
            return null;
        }
        var note = new Note ();
        note.gist = statement.column_text (0);
        foreach (var ask in statement.column_text (1).split ("\n")) {
            if (ask != "") {
                note.asks.add (ask);
            }
        }
        note.deadline = statement.column_text (2);
        run ("UPDATE notes SET used = ? WHERE hash = ?", { now.to_string (), hash });
        return note;
    }

    public void set_note (string hash, Note note, int64 now) throws Error {
        var asks = new StringBuilder ();
        foreach (var ask in note.asks.data) {
            asks.append (ask).append_c ('\n');
        }
        run ("INSERT OR REPLACE INTO notes (hash, gist, asks, deadline, used) VALUES (?, ?, ?, ?, ?)",
             { hash, note.gist, asks.str, note.deadline, now.to_string () });
    }

    // Whether a conversation was picked to be read: 1 or 0, or -1 when it has not been sorted
    public int screened (string hash, int64 now) throws Error {
        var statement = prepare ("SELECT wanted FROM screened WHERE hash = ?", { hash });
        if (statement.step () != Sqlite.ROW) {
            return -1;
        }
        var wanted = statement.column_int (0);
        run ("UPDATE screened SET used = CAST(? AS INTEGER) WHERE hash = ?", { now.to_string (), hash });
        return wanted;
    }

    public void set_screened (string hash, bool wanted, int64 now) throws Error {
        run ("INSERT OR REPLACE INTO screened (hash, wanted, used) VALUES (?, ?, ?)",
             { hash, wanted ? "1" : "0", now.to_string () });
    }

    public void forget_old_notes (int64 now) throws Error {
        run ("DELETE FROM screened WHERE used < CAST(? AS INTEGER)", { (now - WINDOW).to_string () });
        run ("DELETE FROM notes WHERE used < CAST(? AS INTEGER)", { (now - WINDOW).to_string () });
    }

    // Takes out everything made from an account's mail. Ratings stay: they are what the person said.
    public void remove_account (string account_uid) throws Error {
        var needle = "\"account\":%s".printf (quoted (account_uid));
        run ("DELETE FROM todos WHERE instr(refs, ?) > 0", { needle });
        run ("DELETE FROM topics WHERE instr(refs, ?) > 0", { needle });
        run ("DELETE FROM done WHERE instr(refs, ?) > 0", { needle });
    }

    private static string quoted (string value) {
        var node = new Json.Node (Json.NodeType.VALUE);
        node.set_string (value);
        return Json.to_string (node, false);
    }

    // Turning the AI Inbox off: what was made from mail goes, what the person said stays
    public void clear () throws Error {
        exec ("DELETE FROM todos; DELETE FROM topics; DELETE FROM notes; DELETE FROM screened; DELETE FROM done; DELETE FROM meta;");
    }
}
