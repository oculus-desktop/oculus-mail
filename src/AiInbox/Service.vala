/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

/**
 * The AI Inbox of the running program, window or not: when to make it again, and what the person does with it.
 *
 * It runs only after the person turned it on and while AI is allowed. About once an hour on mains power; on battery only
 * while the page is on screen.
 */
public class Mail.AiInbox.Service : Object {
    public const int64 INTERVAL = 60 * 60;
    // How long after a failed run before it is tried by itself again
    private const int64 RETRY = 10 * 60;
    // How soon a run that could not review everything is made again, once more mail is saved
    private const int64 CATCH_UP = 5 * 60;
    private const uint CHECK_EVERY = 5 * 60;

    public enum State {
        // Not turned on, or AI is off
        OFF,
        IDLE,
        WORKING,
        // No installed model is capable enough
        NEEDS_MODEL,
        FAILED
    }

    // What a run is doing, in order
    public enum Step {
        MAIL,
        SORTING,
        FETCHING,
        READING,
        TODOS,
        TOPICS
    }

    private static Service? instance = null;

    public static unowned Service get_default () {
        if (instance == null) {
            instance = new Service ();
        }
        return instance;
    }

    // Something to show has changed: the state, the progress or what is in the store
    public signal void changed ();

    public State state { get; private set; default = State.OFF; }
    public Step step { get; private set; default = Step.MAIL; }
    // Accounts checked or conversations read, of how many, in the steps that count something
    public uint done_count { get; private set; default = 0; }
    public uint total_count { get; private set; default = 0; }
    public string account_name { get; private set; default = ""; }
    public string model_name { get; private set; default = ""; }
    public Store? store { get; private set; default = null; }

    private Settings settings = new Settings ("com.oculusdesktop.mail");
    private Collector collector = new Collector ();
    private Cancellable? cancellable = null;
    // How much had been downloaded when the last run ended
    private uint saved_then = 0;
    private int64 last_attempt = 0;
    private bool shown = false;
    private bool started = false;
    private uint timer = 0;

    public bool enabled {
        get { return settings.get_boolean ("ai-inbox-enabled"); }
    }

    public bool available {
        get { return Marble.AiGate.get_default ().available; }
    }

    // Whether the page is on screen
    public bool visible {
        get { return shown; }
        set {
            shown = value;
            collector.watched = value;
            if (value) {
                maybe_run ();
            }
        }
    }

    public void start () {
        if (started) {
            return;
        }
        started = true;
        try {
            store = new Store (Path.build_filename (Environment.get_user_data_dir (), "mail", "ai-inbox.db"));
        } catch (Error e) {
            warning ("%s", e.message);
            return;
        }

        unowned var session = Backend.Session.get_default ();
        session.account_removed.connect ((account) => {
            try {
                store.remove_account (account.service.uid);
                changed ();
            } catch (Error e) {
                warning ("%s", e.message);
            }
        });

        collector.downloader.finished.connect (() => maybe_run ());
        Marble.AiGate.get_default ().notify["available"].connect (() => {
            if (!available) {
                collector.downloader.stop ();
                if (cancellable != null) {
                    cancellable.cancel ();
                }
            }
            update_state ();
            maybe_run ();
        });
        settings.changed["ai-inbox-enabled"].connect (on_enabled_changed);
        update_state ();

        // Time of day, not time awake, decides: a computer that slept through the hour catches up at the next check
        timer = Timeout.add_seconds (CHECK_EVERY, () => {
            maybe_run ();
            return Source.CONTINUE;
        });
        // Not at once: the mail that came while the program was closed is being fetched
        Timeout.add_seconds (60, () => {
            maybe_run ();
            return Source.REMOVE;
        });
    }

    private void on_enabled_changed () {
        if (!enabled) {
            collector.downloader.stop ();
            if (cancellable != null) {
                cancellable.cancel ();
            }
            try {
                store.clear ();
            } catch (Error e) {
                warning ("%s", e.message);
            }
            last_attempt = 0;
        }
        update_state ();
        maybe_run ();
    }

    private void update_state () {
        if (state != State.WORKING) {
            if (!enabled || !available) {
                state = State.OFF;
            } else if (state == State.OFF) {
                state = State.IDLE;
            }
        }
        changed ();
    }

    public void enable () {
        settings.set_boolean ("ai-inbox-enabled", true);
    }

    public void disable () {
        settings.set_boolean ("ai-inbox-enabled", false);
    }

    public int64 generated {
        get {
            try {
                return store != null ? store.generated () : 0;
            } catch (Error e) {
                return 0;
            }
        }
    }

    // Conversations the last run wanted to read and could not
    public uint unreviewed {
        get {
            try {
                return store != null ? (uint) uint64.parse (store.get_meta ("unreviewed")) : 0;
            } catch (Error e) {
                return 0;
            }
        }
    }

    // On mains, or at any time while the page is on screen
    public static bool is_due (bool on_battery, bool visible, int64 generated, int64 last_attempt, int64 now,
                               int64 interval = INTERVAL) {
        if (on_battery && !visible) {
            return false;
        }
        if (generated > 0 && generated <= now && now - generated < interval) {
            return false;
        }
        return last_attempt <= 0 || last_attempt > now || now - last_attempt >= RETRY;
    }

    // What the power supply says. OCULUS_MODELS_POWER=ac|battery forces the answer; `sysfs` is for the tests.
    public static bool on_battery (string sysfs = "/sys/class/power_supply") {
        var forced = Environment.get_variable ("OCULUS_MODELS_POWER");
        if (forced == "battery" || forced == "ac") {
            return forced == "battery";
        }

        bool battery = false;
        try {
            var dir = Dir.open (sysfs);
            string? name;
            while ((name = dir.read_name ()) != null) {
                string type = "";
                string online = "";
                try {
                    FileUtils.get_contents (Path.build_filename (sysfs, name, "type"), out type);
                    if (type.strip () == "Mains") {
                        FileUtils.get_contents (Path.build_filename (sysfs, name, "online"), out online);
                        if (online.strip () == "1") {
                            return false;
                        }
                    }
                } catch (FileError e) {
                    debug ("%s", e.message);
                }
                battery = battery || type.strip () == "Battery";
            }
        } catch (FileError e) {
            debug ("%s", e.message);
        }
        return battery;
    }

    public void maybe_run () {
        var interval = unreviewed > 0 && collector.downloader.saved > saved_then ? CATCH_UP : INTERVAL;
        if (state != State.OFF && state != State.WORKING
            && is_due (on_battery (), shown, generated, last_attempt, now (), interval)) {
            run.begin ();
        }
    }

    // The Refresh button: now, whatever the hour and the power
    public void refresh () {
        if (state != State.OFF && state != State.WORKING) {
            run.begin ();
        }
    }

    private static int64 now () {
        return get_real_time () / 1000000;
    }

    private async void run () {
        state = State.WORKING;
        done_count = 0;
        total_count = 0;
        step = Step.MAIL;
        account_name = "";
        var running = new Cancellable ();
        cancellable = running;
        last_attempt = now ();
        changed ();

        var next = State.IDLE;
        try {
            var client = new Marble.ModelsClient ();
            client.app_id = "com.oculusdesktop.mail";
            client.thinking = false;
            // The notes are made of the person's mail: never for a model outside this computer
            client.private_content = true;
            var model = yield client.find_best_chat_model (running);
            model_name = model.name;

            var checking = collector.checking.connect ((account, number, count) => {
                account_name = account;
                done_count = number;
                total_count = count;
                changed ();
            });
            GenericArray<Conversation>? conversations = null;
            try {
                conversations = yield collector.collect (now () - WINDOW, running);
            } finally {
                collector.disconnect (checking);
            }
            var generator = new Generator (client, model, store, collector);
            var fetching = collector.fetching.connect ((done, total) => {
                step = Step.FETCHING;
                done_count = done;
                total_count = total;
                changed ();
            });
            generator.sorting.connect ((done, total) => {
                step = Step.SORTING;
                done_count = done;
                total_count = total;
                changed ();
            });
            generator.progress.connect ((done, total) => {
                step = Step.READING;
                done_count = done;
                total_count = total;
                changed ();
            });
            generator.making.connect ((todos) => {
                step = todos ? Step.TODOS : Step.TOPICS;
                changed ();
            });
            try {
                yield generator.run ((!) conversations, now (), running);
            } finally {
                collector.disconnect (fetching);
            }
            saved_then = collector.downloader.saved;
            last_attempt = 0;
        } catch (IOError.CANCELLED e) {
            last_attempt = 0;
        } catch (Marble.ModelsError.NO_MODEL e) {
            next = State.NEEDS_MODEL;
        } catch (Marble.ModelsError.DISABLED e) {
            next = State.IDLE;
        } catch (Error e) {
            warning ("AI Inbox: %s", e.message);
            next = State.FAILED;
        }

        cancellable = null;
        // Turned off while it ran: nothing of the run is kept
        if (!enabled) {
            try {
                store.clear ();
            } catch (Error e) {
                warning ("%s", e.message);
            }
        }
        state = next;
        update_state ();
    }

    private delegate void StoreAction () throws Error;

    private void act (StoreAction action) {
        try {
            action ();
        } catch (Error e) {
            warning ("%s", e.message);
        }
        changed ();
    }

    public void mark_done (string id) {
        act (() => store.mark_done (id));
    }

    public void remind (string id) {
        act (() => store.remind (id, now ()));
    }

    public void rate (string id, int rating) {
        act (() => store.rate (id, rating, now ()));
    }
}
