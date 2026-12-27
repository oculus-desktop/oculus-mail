/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// Saves the week's mail on this computer in the background, so that reading it does not have to wait for the server. An
// IMAP account otherwise only keeps what was opened. Where Camel's IMAP provider can fetch many messages with one
// command (subprojects/), they are asked for that way.
public class Mail.AiInbox.Downloader : Object {
    // Seconds one message gets: it can take a new connection
    public static uint patience = 60;
    // Messages asked for with one command, where that can be done. A test makes it smaller.
    public static uint batch = 20;
    // Bytes of mail after which no more is put in a command, so that large messages do not make one take too long
    private const uint64 BATCH_BYTES = 8 * 1024 * 1024;
    // After this many failures in a row an account is left alone until it is asked about again
    private const uint GIVE_UP = 3;
    // Messages of one account asked for at a time. Some servers make every request wait (Gmail has been seen to take 10
    // seconds for each), and requests side by side wait together. Camel opens three connections by default, and one is
    // left for what the person does.
    private const uint PARALLEL = 2;

    private class Request {
        public Camel.Folder folder;
        public MessageRef message;
    }

    // Messages saved since the program started
    public uint saved { get; private set; default = 0; }
    // Nothing is left to fetch
    public signal void finished ();

    private HashTable<string, Gee.LinkedList<Request>> queues =
        new HashTable<string, Gee.LinkedList<Request>> (str_hash, str_equal);
    private HashTable<string, uint> failures = new HashTable<string, uint> (str_hash, str_equal);
    // How many are at work on each account, and what they are fetching
    private HashTable<string, uint> workers = new HashTable<string, uint> (str_hash, str_equal);
    private GenericSet<string> fetching = new GenericSet<string> (str_hash, str_equal);
    private Cancellable cancellable = new Cancellable ();

    // Whether the message is saved. One being fetched is not asked about: Camel keeps the reader waiting for it
    public bool has (Camel.Folder folder, MessageRef message) {
        return !fetching.contains (key_of (message)) && is_saved (folder, message.uid);
    }

    // Looks for the file and nothing more. Reading it would wait for whoever is fetching the message just then, as when
    // the person has clicked it, and this is asked on the window's thread
    private static bool is_saved (Camel.Folder folder, string uid) {
        try {
            string? path = folder.get_filename (uid);
            if (path != null) {
                return FileUtils.test ((!) path, FileTest.IS_REGULAR);
            }
        } catch (Error e) {
            debug ("AI Inbox: %s", e.message);
        }
        // A kind of folder that keeps no file for each message
        return folder.get_message_cached (uid, null) != null;
    }

    private static string key_of (MessageRef message) {
        return "%s\n%s\n%s".printf (message.account_uid, message.folder, message.uid);
    }

    // Forgets what is waiting, before the week's mail is listed again
    public void reset () {
        queues.remove_all ();
        failures.remove_all ();
    }

    // Stops for good what is being fetched, as when the feature is turned off
    public void stop () {
        cancellable.cancel ();
        cancellable = new Cancellable ();
        workers.remove_all ();
        fetching.remove_all ();
        reset ();
    }

    // `first` puts it ahead of the rest, for a message that is being waited for
    public void add (Camel.Folder folder, MessageRef message, bool first) {
        var queue = queues[message.account_uid];
        if (queue == null) {
            queue = new Gee.LinkedList<Request> ();
            queues[message.account_uid] = queue;
        }
        var request = new Request ();
        request.folder = folder;
        request.message = message;
        if (first) {
            queue.offer_head (request);
        } else {
            queue.offer_tail (request);
        }
        if (workers[message.account_uid] < PARALLEL) {
            workers[message.account_uid] = workers[message.account_uid] + 1;
            work.begin (message.account_uid, cancellable);
        }
    }

    // Whether anything more can be expected for this account
    public bool working (string account_uid) {
        return workers[account_uid] > 0;
    }

    private async void work (string account_uid, Cancellable running) {
        while (!running.is_cancelled () && failures[account_uid] < GIVE_UP) {
            var queue = queues[account_uid];
            var request = queue != null ? queue.poll_head () : null;
            if (request == null) {
                break;
            }
            // Other work of the window goes on between messages
            Idle.add (work.callback, Priority.LOW);
            yield;
            if (running.is_cancelled ()) {
                break;
            }
            // Asked for twice, as when it is waited for, it is fetched once
            if (fetching.contains (key_of (request.message)) || is_saved (request.folder, request.message.uid)) {
                continue;
            }
            fetching.add (key_of (request.message));
            if (Signal.lookup ("fetch-messages", request.folder.get_type ()) != 0) {
                yield fetch_together (account_uid, take_with (account_uid, request), running);
            } else {
                yield fetch (account_uid, request, running);
                fetching.remove (key_of (request.message));
            }
        }
        // What was stopped is no longer counted
        if (running.is_cancelled ()) {
            return;
        }
        if (workers[account_uid] > 1) {
            workers[account_uid] = workers[account_uid] - 1;
            return;
        }
        workers.remove (account_uid);
        if (workers.size () == 0) {
            finished ();
        }
    }

    // The request with those next in the queue that one command can fetch along with it
    private Gee.ArrayList<Request> take_with (string account_uid, Request first) {
        var taken = new Gee.ArrayList<Request> ();
        taken.add (first);
        var bytes = size_of (first);
        var queue = queues[account_uid];
        while (queue != null && !queue.is_empty && taken.size < batch && bytes < BATCH_BYTES) {
            var next = queue.peek_head ();
            if (next.folder != first.folder) {
                break;
            }
            queue.poll_head ();
            if (!fetching.contains (key_of (next.message)) && !is_saved (next.folder, next.message.uid)) {
                fetching.add (key_of (next.message));
                taken.add (next);
                bytes += size_of (next);
            }
        }
        return taken;
    }

    private static uint64 size_of (Request request) {
        var info = request.folder.get_message_info (request.message.uid);
        return info != null ? info.size : 0;
    }

    private async void fetch_together (string account_uid, Gee.ArrayList<Request> requests, Cancellable running) {
        var folder = requests[0].folder;
        string[] uids = {};
        foreach (var request in requests) {
            uids += request.message.uid;
        }

        var limited = new Cancellable ();
        var handler = running.connect (() => limited.cancel ());
        uint timer = 0;
        timer = Timeout.add_seconds (2 * patience, () => {
            timer = 0;
            limited.cancel ();
            return Source.REMOVE;
        });

        // The signal blocks until the server has answered
        int count = -1;
        SourceFunc resume = fetch_together.callback;
        new Thread<void*> ("ai-inbox-fetch", () => {
            int result = -1;
            Signal.emit_by_name (folder, "fetch-messages", uids, limited, out result);
            count = result;
            Idle.add ((owned) resume);
            return null;
        });
        yield;

        if (timer != 0) {
            Source.remove (timer);
        }
        running.disconnect (handler);
        foreach (var request in requests) {
            fetching.remove (key_of (request.message));
        }
        if (count < 0) {
            failures[account_uid] = failures[account_uid] + 1;
        } else {
            failures.remove (account_uid);
            saved += count;
        }
    }

    private async void fetch (string account_uid, Request request, Cancellable running) {
        var limited = new Cancellable ();
        var handler = running.connect (() => limited.cancel ());
        uint timer = 0;
        timer = Timeout.add_seconds (patience, () => {
            timer = 0;
            limited.cancel ();
            return Source.REMOVE;
        });
        try {
            yield request.folder.get_message (request.message.uid, Priority.LOW, limited);
            failures.remove (account_uid);
            saved++;
        } catch (Error e) {
            failures[account_uid] = failures[account_uid] + 1;
            debug ("AI Inbox: could not download a message: %s", e.message);
        }
        if (timer != 0) {
            Source.remove (timer);
        }
        running.disconnect (handler);
    }
}
