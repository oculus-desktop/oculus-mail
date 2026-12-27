/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

/**
 * The AI Inbox page. Everything on it that came from mail or from the model is shown as plain text, and nothing on it
 * follows a link: the only things it opens are messages.
 */
public class Mail.AiInbox.View : Gtk.Box {
    // How many suggestions show before "Show more"
    private const int FIRST_TODOS = 5;

    // The person asked to see a message
    public signal void open_message (MessageRef message);
    // All of a to-do's messages, the one it is about first
    public signal void open_todo (GenericArray<MessageRef> messages);

    private Service service;
    private Gtk.Label updated_label;
    private Gtk.Button refresh_button;
    private Gtk.MenuButton menu_button;
    private Adw.Spinner opening_spinner;
    private Gtk.Box banners;
    private Gtk.ProgressBar progress_bar;
    private Gtk.Label progress_label;
    private Gtk.Box progress_row;
    private Gtk.Box content;
    private Gtk.ScrolledWindow scrolled;
    public Gtk.HeaderBar header_bar { get; private set; }

    private bool all_todos = false;
    // What the content was built from: it is built again only when this changes, so an open list is not taken away
    private string shown = "";
    // A topic's list that is open. Nothing is built again under it: taking its button away while it holds the pointer
    // leaves the window deaf to clicks.
    private Gtk.Popover? open_list = null;

    public View (Service service) {
        Object (orientation: Gtk.Orientation.VERTICAL);
        this.service = service;
        service.changed.connect (update);
        update ();
    }

    construct {
        hexpand = true;
        vexpand = true;
        add_css_class (Granite.STYLE_CLASS_VIEW);
        add_css_class ("ai-inbox");
        Marble.Flat.page (this);

        updated_label = new Gtk.Label ("");
        updated_label.add_css_class (Granite.CssClass.DIM);

        refresh_button = new Gtk.Button.from_icon_name ("view-refresh-symbolic") {
            tooltip_text = _("Update now")
        };
        refresh_button.clicked.connect (() => service.refresh ());

        var off_button = new Gtk.Button.with_label (_("Turn Off AI Inbox"));
        off_button.add_css_class (Granite.STYLE_CLASS_FLAT);
        var off_popover = new Gtk.Popover () {
            child = off_button,
            has_arrow = false
        };
        off_button.clicked.connect (() => {
            off_popover.popdown ();
            service.disable ();
        });
        menu_button = new Gtk.MenuButton () {
            icon_name = "view-more-symbolic",
            popover = off_popover,
            tooltip_text = _("AI Inbox options")
        };

        header_bar = new Gtk.HeaderBar () {
            title_widget = new Gtk.Label (_("AI Inbox")) { css_classes = { "title" } }
        };
        Utils.follow_window_controls (header_bar, Gtk.PackType.END);
        header_bar.add_css_class (Granite.STYLE_CLASS_FLAT);
        header_bar.add_css_class ("beside-divider");
        header_bar.pack_end (menu_button);
        header_bar.pack_end (refresh_button);
        header_bar.pack_end (updated_label);
        opening_spinner = new Adw.Spinner () {
            visible = false,
            tooltip_text = _("Opening the message")
        };
        header_bar.pack_end (opening_spinner);
        append (header_bar);

        banners = new Gtk.Box (VERTICAL, 6);

        progress_bar = new Gtk.ProgressBar ();
        progress_label = new Gtk.Label ("") {
            wrap = true
        };
        progress_label.add_css_class (Granite.CssClass.DIM);
        // Turns while a step has nothing to count, so it is plain the run has not stopped
        progress_row = new Gtk.Box (HORIZONTAL, 6) {
            halign = CENTER
        };
        progress_row.append (new Adw.Spinner ());
        progress_row.append (progress_label);

        content = new Gtk.Box (VERTICAL, 12);

        var page = new Gtk.Box (VERTICAL, 12) {
            margin_top = 12,
            margin_bottom = 24,
            margin_start = 18,
            margin_end = 18
        };
        page.append (banners);
        page.append (progress_bar);
        page.append (progress_row);
        page.append (content);

        scrolled = new Gtk.ScrolledWindow () {
            child = new Adw.Clamp () {
                child = page,
                maximum_size = 760
            },
            hscrollbar_policy = NEVER,
            vexpand = true
        };
        append (scrolled);
    }

    private void show_progress () {
        double part = 0;
        string doing;
        switch (service.step) {
            case SORTING:
                doing = _("Sorting by sender and subject: %u of %u conversations").printf (service.done_count, service.total_count);
                part = service.total_count > 0 ? (double) service.done_count / service.total_count : 1.0;
                break;
            case FETCHING:
                doing = _("Getting messages: %u of %u").printf (service.done_count, service.total_count);
                part = service.total_count > 0 ? (double) service.done_count / service.total_count : 1.0;
                break;
            case READING:
                doing = _("Reading conversations: %u of %u").printf (service.done_count, service.total_count);
                part = service.total_count > 0 ? (double) service.done_count / service.total_count : 1.0;
                break;
            case TODOS:
                doing = _("Finding your to-dos");
                break;
            case TOPICS:
                doing = _("Finding topics to catch up on");
                break;
            default:
                doing = _("Checking for new mail");
                if (service.total_count > 0) {
                    doing = _("Checking for new mail: %s (%u of %u)").printf (service.account_name, service.done_count,
                                                                             service.total_count);
                    part = (double) (service.done_count - 1) / service.total_count;
                }
                break;
        }
        const int STEPS = 6;
        progress_bar.fraction = ((int) service.step + part) / STEPS;
        progress_label.label = _("Step %d of %d. %s…").printf ((int) service.step + 1, STEPS, doing);
    }

    // While a message that was asked for is being found
    public bool opening {
        set { opening_spinner.visible = value; }
    }

    private static Gtk.Label text (string label, string? css = null, bool wrap = true) {
        var widget = new Gtk.Label (label) {
            use_markup = false,
            xalign = 0,
            wrap = wrap,
            wrap_mode = Pango.WrapMode.WORD_CHAR
        };
        if (css != null) {
            widget.add_css_class (css);
        }
        return widget;
    }

    private static string when (int64 date) {
        var then = new DateTime.from_unix_local (date);
        var now = new DateTime.now_local ();
        if (then.get_year () == now.get_year () && then.get_day_of_year () == now.get_day_of_year ()) {
            return then.format (_("%-l:%M %p"));
        }
        return then.format (_("%a %-e %b"));
    }

    private static string ago (int64 date) {
        var minutes = (int) ((get_real_time () / 1000000 - date) / 60);
        if (minutes < 1) {
            return _("Updated just now");
        }
        if (minutes < 60) {
            return ngettext ("Updated %d min ago", "Updated %d min ago", minutes).printf (minutes);
        }
        if (minutes < 24 * 60) {
            return ngettext ("Updated %d hour ago", "Updated %d hours ago", minutes / 60).printf (minutes / 60);
        }
        return _("Updated %s").printf (when (date));
    }

    private static void empty (Gtk.Box box) {
        Gtk.Widget? child;
        while ((child = box.get_first_child ()) != null) {
            box.remove (child);
        }
    }

    public void update () {
        var generated = service.generated;
        var working = service.state == Service.State.WORKING;
        var on = service.enabled && service.available;

        updated_label.label = on && generated > 0 ? ago (generated) : "";
        refresh_button.visible = on;
        refresh_button.sensitive = !working;
        menu_button.visible = service.enabled;

        progress_bar.visible = working;
        progress_row.visible = working;
        if (working) {
            show_progress ();
        }

        var todos = new GenericArray<Todo> ();
        var reminders = new GenericArray<Todo> ();
        var topics = new GenericArray<Topic> ();
        if (service.store != null && on) {
            try {
                todos = service.store.todos (false);
                reminders = service.store.todos (true);
                topics = service.store.topics ();
            } catch (Error e) {
                warning ("%s", e.message);
            }
        }

        if (open_list != null) {
            return;
        }

        var battery = on && Service.on_battery ();
        var signature = new StringBuilder ();
        signature.append_printf ("%d %d %d %d %d %lld %s", (int) service.enabled, (int) service.available, (int) service.state,
                                 (int) battery, (int) all_todos, generated, service.model_name);
        signature.append_printf (" %u", service.unreviewed);
        foreach (var todo in reminders.data) {
            signature.append_printf (" R%s:%d", todo.id, todo.rating);
        }
        foreach (var todo in todos.data) {
            signature.append_printf (" T%s:%d", todo.id, todo.rating);
        }
        if (signature.str == shown) {
            return;
        }
        shown = signature.str;

        var position = scrolled.vadjustment.value;
        empty (banners);
        empty (content);

        if (!service.available) {
            content.append (text (_("AI is turned off."), Granite.CssClass.DIM));
            return;
        }
        if (!service.enabled) {
            content.append (build_welcome ());
            return;
        }

        if (service.state == Service.State.NEEDS_MODEL) {
            var settings = new Gtk.Button.with_label (_("AI Settings"));
            settings.clicked.connect (() => {
                new Gtk.UriLauncher ("settings://system/ai").launch.begin (get_root () as Gtk.Window, null);
            });
            banners.append (build_banner (_("The AI Inbox needs a larger model than any installed."), "dialog-warning-symbolic", settings));
        } else if (service.state == Service.State.FAILED) {
            banners.append (build_banner (_("The AI Inbox could not be updated. It will be tried again."), "dialog-warning-symbolic", null));
        }
        var unreviewed = service.unreviewed;
        if (on && service.state != Service.State.WORKING && unreviewed > 0) {
            var message = ngettext (
                "Not all messages were reviewed: %u conversation has mail still to be downloaded. Keep Mail open for better suggestions and to-dos.",
                "Not all messages were reviewed: %u conversations have mail still to be downloaded. Keep Mail open for better suggestions and to-dos.",
                unreviewed).printf (unreviewed);
            banners.append (build_banner (message, "dialog-information-symbolic", null));
        }
        if (battery) {
            banners.append (build_banner (_("On battery. The AI Inbox updates only while this page is open."), "battery-good-symbolic", null));
        }

        if (reminders.length > 0) {
            content.append (text (_("Reminders"), "title-4"));
            var list = build_list ();
            foreach (var todo in reminders.data) {
                list.append (build_todo (todo));
            }
            content.append (list);
        }

        if (generated == 0) {
            if (!working && service.state != Service.State.NEEDS_MODEL) {
                content.append (text (_("Your to-dos and topics have not been made yet."), Granite.CssClass.DIM));
            }
            return;
        }

        content.append (text (_("Suggested to-dos"), "title-4"));
        if (todos.length == 0) {
            content.append (text (_("Nothing to do from the last 7 days."), Granite.CssClass.DIM));
        } else {
            var list = build_list ();
            var count = all_todos ? (int) todos.length : int.min (FIRST_TODOS, (int) todos.length);
            for (int i = 0; i < count; i++) {
                list.append (build_todo (todos[i]));
            }
            content.append (list);
            var more = (int) todos.length - count;
            if (more > 0) {
                var button = new Gtk.Button.with_label (ngettext ("Show %d more", "Show %d more", more).printf (more)) {
                    halign = CENTER
                };
                button.add_css_class (Granite.STYLE_CLASS_FLAT);
                button.clicked.connect (() => {
                    all_todos = true;
                    update ();
                });
                content.append (button);
            }
        }

        if (topics.length > 0) {
            content.append (text (_("Topics to catch up on"), "title-4"));
            var grid = new Gtk.Grid () {
                column_spacing = 12,
                row_spacing = 12,
                column_homogeneous = true
            };
            for (int i = 0; i < topics.length; i++) {
                grid.attach (build_topic (topics[i]), i % 2, i / 2);
            }
            content.append (grid);
        }

        var footer = text (service.model_name != ""
                           ? _("Made on this computer by %s. It can make mistakes.").printf (service.model_name)
                           : _("Made on this computer. It can make mistakes."), Granite.CssClass.DIM);
        footer.justify = CENTER;
        footer.halign = CENTER;
        content.append (footer);

        // Back where the person was, once the new content has its height
        Idle.add (() => {
            scrolled.vadjustment.value = position;
            return Source.REMOVE;
        });
    }

    private Gtk.Widget build_welcome () {
        var icon = new Gtk.Image.from_icon_name ("ai-ask-symbolic") {
            pixel_size = 48,
            margin_top = 48
        };
        var title = text (_("AI Inbox"), "title-2");
        var description = text (_("Get to-dos and topics to catch up on, made from the last 7 days of your inboxes. A model on this computer reads the mail; nothing is sent anywhere."));
        description.justify = CENTER;
        description.max_width_chars = 50;
        title.halign = CENTER;
        description.halign = CENTER;
        var button = new Gtk.Button.with_label (_("Turn On")) {
            halign = CENTER,
            margin_top = 6
        };
        button.add_css_class ("suggested-action");
        button.clicked.connect (() => service.enable ());

        var box = new Gtk.Box (VERTICAL, 12);
        box.append (icon);
        box.append (title);
        box.append (description);
        box.append (button);
        return box;
    }

    private static Gtk.Widget build_banner (string message, string icon, Gtk.Button? action) {
        var box = new Gtk.Box (HORIZONTAL, 9);
        box.add_css_class (Granite.CssClass.CARD);
        box.add_css_class ("ai-banner");
        box.append (new Gtk.Image.from_icon_name (icon));
        var label = text (message);
        label.hexpand = true;
        box.append (label);
        if (action != null) {
            box.append (action);
        }
        return box;
    }

    private static Gtk.ListBox build_list () {
        var list = new Gtk.ListBox () {
            selection_mode = NONE,
            show_separators = true
        };
        list.add_css_class (Granite.CssClass.CARD);
        list.add_css_class ("ai-todos");
        return list;
    }

    private string account_name (string account_uid) {
        foreach (var account in Backend.Session.get_default ().get_accounts ()) {
            if (account.service.uid == account_uid) {
                return account.service.display_name;
            }
        }
        return "";
    }

    private Gtk.ToggleButton build_rating (Todo todo, int rating, string icon, string tooltip) {
        var button = new Gtk.ToggleButton () {
            icon_name = icon,
            tooltip_text = tooltip,
            active = todo.rating == rating
        };
        button.add_css_class (Granite.STYLE_CLASS_FLAT);
        // Pressing the one that is on takes the rating back
        button.clicked.connect (() => service.rate (todo.id, button.active ? rating : 0));
        return button;
    }

    private Gtk.ListBoxRow build_todo (Todo todo) {
        var done = new Gtk.Button.from_icon_name ("object-select-symbolic") {
            tooltip_text = _("Mark as done"),
            valign = START
        };
        done.add_css_class ("ai-done");
        done.clicked.connect (() => service.mark_done (todo.id));

        var words = new Gtk.Box (VERTICAL, 2) {
            hexpand = true
        };
        words.append (text (todo.subject, "ai-subject"));
        words.append (text (todo.summary));

        var meta = new Gtk.Box (HORIZONTAL, 6);
        if (todo.refs.length > 0) {
            var first = todo.refs[0];
            var parts = new StringBuilder ();
            var account = account_name (first.account_uid);
            if (account != "") {
                parts.append (account).append (" · ");
            }
            parts.append (first.from).append (" · ").append (when (first.date)).append (" · ");
            parts.append (ngettext ("%u message", "%u messages", todo.refs.length).printf (todo.refs.length));
            var label = text (parts.str, Granite.CssClass.DIM, false);
            label.ellipsize = END;
            label.hexpand = true;
            meta.append (label);
        }
        meta.append (build_rating (todo, 1, "thumbs-up-symbolic", _("Helpful")));
        meta.append (build_rating (todo, -1, "thumbs-down-symbolic", _("Not helpful")));
        words.append (meta);

        var actions = new Gtk.Box (HORIZONTAL, 6) {
            valign = START
        };
        if (!todo.reminded) {
            var remind = new Gtk.Button () {
                child = new Gtk.Image.from_icon_name ("alarm-symbolic"),
                tooltip_text = _("Remind me")
            };
            remind.clicked.connect (() => service.remind (todo.id));
            actions.append (remind);
        }
        var view = new Gtk.Button.with_label (_("View"));
        view.clicked.connect (() => {
            open_todo (todo.refs);
        });
        actions.append (view);

        var box = new Gtk.Box (HORIZONTAL, 12) {
            margin_top = 9,
            margin_bottom = 9,
            margin_start = 12,
            margin_end = 12
        };
        box.append (done);
        box.append (words);
        box.append (actions);

        return new Gtk.ListBoxRow () {
            child = box,
            activatable = false
        };
    }

    private static string topic_icon (string icon) {
        switch (icon) {
            case "work": return "applications-office-symbolic";
            case "code": return "applications-development-symbolic";
            case "money": return "accessories-calculator-symbolic";
            case "home": return "user-home-symbolic";
            case "travel": return "mark-location-symbolic";
            case "people": return "system-users-symbolic";
            case "shopping": return "emblem-package-symbolic";
            case "health": return "emblem-favorite-symbolic";
            case "events": return "office-calendar-symbolic";
            default: return "mail-unread-symbolic";
        }
    }

    private Gtk.Widget build_topic (Topic topic) {
        var title = new Gtk.Box (HORIZONTAL, 6);
        title.append (new Gtk.Image.from_icon_name (topic_icon (topic.icon)));
        var subject = text (topic.subject, "ai-subject");
        subject.hexpand = true;
        title.append (subject);

        var summary = text (topic.summary);
        summary.vexpand = true;
        summary.yalign = 0;
        // Two columns share the page, however long a summary is
        summary.max_width_chars = 30;
        summary.width_chars = 20;

        var list = new Gtk.ListBox () {
            selection_mode = NONE
        };
        list.add_css_class ("ai-topic-messages");
        foreach (var message in topic.refs.data) {
            var top = new Gtk.Box (HORIZONTAL, 12);
            var from = text (message.from, "ai-subject", false);
            from.hexpand = true;
            from.ellipsize = END;
            top.append (from);
            top.append (text (when (message.date), Granite.CssClass.DIM, false));

            var line = text (message.subject, null, false);
            line.ellipsize = END;
            line.max_width_chars = 40;

            var row_box = new Gtk.Box (VERTICAL, 2) {
                margin_top = 6,
                margin_bottom = 6,
                margin_start = 6,
                margin_end = 6
            };
            row_box.append (top);
            row_box.append (line);
            list.append (new Gtk.ListBoxRow () { child = row_box });
        }

        var popover = new Gtk.Popover () {
            child = new Gtk.ScrolledWindow () {
                child = list,
                hscrollbar_policy = NEVER,
                propagate_natural_height = true,
                max_content_height = 360,
                width_request = 320
            }
        };
        popover.show.connect (() => open_list = popover);
        popover.closed.connect (() => {
            open_list = null;
            // What changed meanwhile is shown now, once the popover has finished closing
            Idle.add (() => {
                update ();
                return Source.REMOVE;
            });
        });
        list.row_activated.connect ((row) => {
            popover.popdown ();
            open_message (topic.refs[row.get_index ()]);
        });

        var button = new Gtk.MenuButton () {
            label = ngettext ("%u message", "%u messages", topic.refs.length).printf (topic.refs.length),
            popover = popover,
            halign = START,
            always_show_arrow = true
        };

        var box = new Gtk.Box (VERTICAL, 6);
        box.add_css_class (Granite.CssClass.CARD);
        box.add_css_class ("ai-topic");
        box.append (title);
        box.append (summary);
        box.append (button);
        return box;
    }
}
