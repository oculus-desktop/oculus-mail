/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

namespace Mail.AiInbox {
    // Where the text of a message comes from
    public interface Reader : Object {
        // Asks for a message that will be read, so it can be on its way
        public abstract void want (MessageRef message);
        // Waits, only so long, for messages to be where they can be read
        public abstract async void obtain (GenericArray<MessageRef> messages, Cancellable? cancellable = null) throws Error;
        // The message as the model may get it, or null for one that is left out (encrypted, or gone)
        public abstract async string? read (MessageRef message, Cancellable? cancellable = null) throws Error;
    }
}

// One run: conversations sorted by sender and subject, notes on the conversations that changed, then the to-dos and topics from all the notes. The requests go one at
// a time, so another app's question is never kept waiting for long.
public class Mail.AiInbox.Generator : Object {
    // How far the reading of conversations is
    public signal void progress (uint done, uint total);
    // How far the sorting is
    public signal void sorting (uint done, uint total);
    // The notes are done: the to-dos (or, after them, the topics) are being made
    public signal void making (bool todos);

    private Marble.ModelsClient client;
    private Marble.ChatModel model;
    private Store store;
    private Reader reader;

    public Generator (Marble.ModelsClient client, Marble.ChatModel model, Store store, Reader reader) {
        this.client = client;
        this.model = model;
        this.store = store;
        this.reader = reader;
    }

    private async Json.Object ask (string prompt, string input, Json.Object schema, int max_tokens,
                                   Cancellable? cancellable) throws Error {
        client.max_tokens = max_tokens;
        return yield client.ask_json (model, prompt, input, schema, cancellable);
    }

    private string hash (Conversation conversation) {
        var text = new StringBuilder ();
        text.append (model.id).append_c ('\n').append (Pipeline.VERSION).append (conversation.answered ? "r" : "");
        foreach (var message in conversation.refs.data) {
            text.append_c ('\n').append (message.key);
        }
        return Checksum.compute_for_string (ChecksumType.SHA256, text.str);
    }

    private static bool complete (Conversation conversation) {
        foreach (var message in conversation.refs.data) {
            if (message.missing) {
                return false;
            }
        }
        return true;
    }

    // A conversation as the model reads it, under number `n`, or null when none of its messages may be read
    private async string? read (Conversation conversation, int n, Cancellable? cancellable) throws Error {
        var text = new StringBuilder ();
        var first = int.max (0, (int) conversation.refs.length - Pipeline.MESSAGES_PER_CONVERSATION);
        for (int i = first; i < conversation.refs.length; i++) {
            var message = conversation.refs[i];
            var body = yield reader.read (message, cancellable);
            if (body == null) {
                continue;
            }
            var date = new DateTime.from_unix_local (message.date).format ("%a %e %b %Y");
            text.append (NeedsReply.build_message (n, message.from, message.subject, date, body)).append_c ('\n');
        }
        if (text.len == 0) {
            return null;
        }
        if (conversation.answered) {
            text.append_printf ("The reader has replied in conversation %d.\n", n);
        }
        return text.str;
    }

    private static void add_messages_to (GenericArray<MessageRef> messages, Conversation conversation) {
        var first = int.max (0, (int) conversation.refs.length - Pipeline.MESSAGES_PER_CONVERSATION);
        for (int i = (int) conversation.refs.length - 1; i >= first; i--) {
            messages.add (conversation.refs[i]);
        }
    }

    // Which conversations are to be read: those noted before, then up to MAX_OPENED of the others, the ones the person
    // answered or flagged first and then those the model picks from sender and subject
    private async bool[] screen (GenericArray<Conversation> conversations, int64 now, Cancellable? cancellable) throws Error {
        var read_them = new bool[conversations.length];
        var picked = new bool[conversations.length];
        var unsorted = new GenericArray<int> ();
        var opened = 0;
        for (int i = 0; i < conversations.length; i++) {
            var conversation = conversations[i];
            var key = hash (conversation);
            if (store.note (key, now) != null) {
                read_them[i] = true;
            } else if (conversation.answered || conversation.flagged) {
                picked[i] = true;
            } else {
                var before = store.screened (key, now);
                if (before < 0) {
                    unsorted.add (i);
                } else {
                    picked[i] = before == 1;
                }
            }
        }

        uint sorted = conversations.length - unsorted.length;
        sorting (sorted, conversations.length);
        for (int start = 0; start < unsorted.length; start += Pipeline.SCREEN_BATCH) {
            var count = int.min (Pipeline.SCREEN_BATCH, (int) unsorted.length - start);
            var lines = new StringBuilder ();
            for (int i = 0; i < count; i++) {
                lines.append_printf ("%d. %s\n", i + 1, Pipeline.headline (conversations[unsorted[start + i]]));
            }
            try {
                var answer = yield ask (Pipeline.SCREEN_PROMPT, lines.str, Pipeline.screen_schema (count), 800, cancellable);
                var open = Pipeline.parse_screen (answer, count);
                for (int i = 0; i < count; i++) {
                    var index = unsorted[start + i];
                    store.set_screened (hash (conversations[index]), open[i], now);
                    picked[index] = open[i];
                    if (open[i]) {
                        var messages = new GenericArray<MessageRef> ();
                        add_messages_to (messages, conversations[index]);
                        foreach (var message in messages.data) {
                            reader.want (message);
                        }
                    }
                }
            } catch (Marble.ModelsError.FAILED e) {
                // These are sorted another time
                warning ("AI Inbox: %s", e.message);
            }
            sorted += count;
            sorting (sorted, conversations.length);
        }

        // The person's own marks come first, then the newest: the list is in that order
        foreach (var marked in new bool[] { true, false }) {
            for (int i = 0; i < conversations.length && opened < Pipeline.MAX_OPENED; i++) {
                if (picked[i] && !read_them[i] && (conversations[i].answered || conversations[i].flagged) == marked) {
                    read_them[i] = true;
                    opened++;
                }
            }
        }
        return read_them;
    }

    // The note on every conversation that has one, by its place in the list. What was noted before is not read again.
    private async Note?[] take_notes (GenericArray<Conversation> conversations, bool[] wanted, int64 now,
                                      Cancellable? cancellable) throws Error {
        var notes = new Note?[conversations.length];
        var unread = new GenericArray<int> ();
        var needed = new GenericArray<MessageRef> ();
        uint total = 0;
        for (int i = 0; i < conversations.length; i++) {
            if (!wanted[i]) {
                continue;
            }
            total++;
            notes[i] = store.note (hash (conversations[i]), now);
            if (notes[i] == null) {
                unread.add (i);
                add_messages_to (needed, conversations[i]);
            }
        }
        if (needed.length > 0) {
            yield reader.obtain (needed, cancellable);
        }

        uint read_count = total - unread.length;
        progress (read_count, total);

        int next = 0;
        uint failed = 0;
        uint asked = 0;
        Error? last_error = null;
        string? held = null;
        while (next < unread.length) {
            var texts = new StringBuilder ();
            var batch = new GenericArray<int> ();
            while (next < unread.length && batch.length < Pipeline.BATCH_CONVERSATIONS) {
                var text = held ?? yield read (conversations[unread[next]], (int) batch.length + 1, cancellable);
                held = null;
                if (text == null) {
                    next++;
                    read_count++;
                    continue;
                }
                if (batch.length > 0 && texts.len + text.length > Pipeline.BATCH_CHARS) {
                    break;
                }
                texts.append (text);
                batch.add (unread[next]);
                next++;
            }
            if (batch.length == 0) {
                continue;
            }

            asked++;
            try {
                var answer = yield ask (Pipeline.NOTES_PROMPT, texts.str, Pipeline.notes_schema ((int) batch.length), 2500, cancellable);
                var parsed = Pipeline.parse_notes (answer, (int) batch.length);
                for (int i = 0; i < batch.length; i++) {
                    if (parsed[i] != null) {
                        notes[batch[i]] = parsed[i];
                        // One made without all its mail is not kept, so the rest is read another time
                        if (complete (conversations[batch[i]])) {
                            store.set_note (hash (conversations[batch[i]]), parsed[i], now);
                        }
                    }
                }
            } catch (Marble.ModelsError.FAILED e) {
                // One answer that could not be read costs its conversations until the next run
                warning ("AI Inbox: %s", e.message);
                failed++;
                last_error = e;
            }
            read_count += batch.length;
            progress (read_count, total);
        }

        if (asked > 0 && failed == asked) {
            throw last_error;
        }
        return notes;
    }

    private async GenericArray<Pipeline.Candidate> combine (bool todos, GenericArray<Pipeline.Item> items,
                                                            GenericArray<Todo> handled, DateTime today,
                                                            Cancellable? cancellable) throws Error {
        var words = new StringBuilder ();
        var lengths = new int[items.length];
        for (int i = 0; i < items.length; i++) {
            lengths[i] = items[i].text.length + 8;
            words.append (items[i].text).append_c ('\n');
        }
        var liked = todos ? store.ratings_like (words.str, 1, 8) : new GenericArray<Todo> ();
        var disliked = todos ? store.ratings_like (words.str, -1, 8) : new GenericArray<Todo> ();

        // Room for the notes: the model's context less the answer and the rest of the request, at about two letters a token
        var budget = (int.max (model.context, 8192) - 5000) * 2;
        var batches = Pipeline.batches (lengths, budget, int.MAX);
        var found = new GenericArray<Pipeline.Candidate> ();
        foreach (var batch in batches.data) {
            var part = new GenericArray<Pipeline.Item> ();
            for (int i = 0; i < batch.length; i++) {
                part.add (items[batch[i]]);
            }
            var answer = yield ask (todos ? Pipeline.TODOS_PROMPT : Pipeline.TOPICS_PROMPT,
                                    Pipeline.build_combine (part, today, handled, liked, disliked),
                                    todos ? Pipeline.todos_schema () : Pipeline.topics_schema (), todos ? 4096 : 2048, cancellable);
            var candidates = todos ? Pipeline.parse_todos (answer, part, (int) handled.length) : Pipeline.parse_topics (answer, part);
            foreach (var candidate in candidates.data) {
                found.add (candidate);
            }
        }

        // Too many notes for one request: what each part proposed is combined once more
        if (batches.length > 1 && found.length < items.length) {
            var again = new GenericArray<Pipeline.Item> ();
            foreach (var candidate in found.data) {
                var item = new Pipeline.Item ();
                item.text = candidate.subject + ": " + candidate.summary;
                item.conversations = candidate.conversations;
                again.add (item);
            }
            return yield combine (todos, again, handled, today, cancellable);
        }
        return found;
    }

    public async void run (GenericArray<Conversation> conversations, int64 now, Cancellable? cancellable = null) throws Error {
        var wanted = yield screen (conversations, now, cancellable);
        var notes = yield take_notes (conversations, wanted, now, cancellable);

        var all = new GenericArray<Pipeline.Item> ();
        var asking = new GenericArray<Pipeline.Item> ();
        var headlines = 0;
        uint unreviewed = 0;
        for (int i = 0; i < conversations.length; i++) {
            if (wanted[i] && (notes[i] == null || !complete (conversations[i]))) {
                unreviewed++;
            }
            if (notes[i] == null) {
                if (headlines < Pipeline.MAX_HEADLINES) {
                    var line = new Pipeline.Item ();
                    line.text = Pipeline.headline (conversations[i]);
                    line.conversations.add (i);
                    all.add (line);
                    headlines++;
                }
                continue;
            }
            var item = new Pipeline.Item ();
            item.text = Pipeline.note_line (conversations[i], notes[i]);
            item.conversations.add (i);
            all.add (item);
            if (notes[i].asks.length > 0) {
                asking.add (item);
            }
        }

        var done = store.done (now);
        var reminders = store.todos (true);
        var handled = new GenericArray<Todo> ();
        foreach (var todo in done.data) {
            handled.add (todo);
        }
        foreach (var todo in reminders.data) {
            handled.add (todo);
        }

        var today = new DateTime.from_unix_local (now);
        making (true);
        var candidates = asking.length > 0 ? yield combine (true, asking, handled, today, cancellable)
                                           : new GenericArray<Pipeline.Candidate> ();
        making (false);
        var topic_candidates = all.length > 0 ? yield combine (false, all, new GenericArray<Todo> (), today, cancellable)
                                              : new GenericArray<Pipeline.Candidate> ();

        // Read again: something may have been marked done while the model was at work
        var todos = Pipeline.reconcile (candidates, conversations, store.done (now), store.todos (true), store.todos (false));
        if (todos.length > Pipeline.MAX_TODOS) {
            todos.remove_range (Pipeline.MAX_TODOS, todos.length - Pipeline.MAX_TODOS);
        }

        var topics = new GenericArray<Topic> ();
        foreach (var candidate in topic_candidates.data) {
            if (topics.length >= Pipeline.MAX_TOPICS) {
                break;
            }
            var topic = new Topic ();
            topic.icon = candidate.icon;
            topic.subject = candidate.subject;
            topic.summary = candidate.summary;
            topic.refs = Pipeline.refs_of (candidate.conversations, conversations);
            topic.refs.sort_with_data ((a, b) => a.date > b.date ? -1 : (a.date < b.date ? 1 : 0));
            topics.add (topic);
        }

        // When it was finished, not begun: the next run is timed from here
        store.set_digest (todos, topics, int64.max (now, get_real_time () / 1000000));
        store.set_meta ("unreviewed", unreviewed.to_string ());
        store.forget_old_notes (now);
    }
}
