/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// Saves the week's mail on this computer in the background, one message at a time for each account, so that reading it
// does not have to wait for the server. An IMAP account otherwise only keeps what was opened.
public class Mail.AiInbox.Downloader : Object {
    // Seconds one message gets: it can take a new connection
    public static uint patience = 60;
    // After this many failures in a row an account is left alone until it is asked about again
    private const uint GIVE_UP = 3;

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
    private GenericSet<string> busy = new GenericSet<string> (str_hash, str_equal);
    private Cancellable cancellable = new Cancellable ();

    public static bool is_saved (Camel.Folder folder, string uid) {
        return folder.get_message_cached (uid, null) != null;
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
        if (!busy.contains (message.account_uid)) {
            busy.add (message.account_uid);
            work.begin (message.account_uid, cancellable);
        }
    }

    // Whether anything more can be expected for this account
    public bool working (string account_uid) {
        return busy.contains (account_uid);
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
            if (!is_saved (request.folder, request.message.uid)) {
                yield fetch (account_uid, request, running);
            }
        }
        busy.remove (account_uid);
        if (busy.length == 0) {
            finished ();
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
