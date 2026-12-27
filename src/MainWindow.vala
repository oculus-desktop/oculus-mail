// -*- Mode: vala; indent-tabs-mode: nil; tab-width: 4 -*-
/*-
 * Copyright (c) 2017 elementary LLC. (https://elementary.io)
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.MainWindow : Gtk.ApplicationWindow {
    private Gtk.Paned ai_paned;
    private AiInbox.View ai_view;
    private Gtk.Paned paned_end;
    private Gtk.Paned paned_start;

    private FolderList folders_list_view;
    private Granite.Toast move_toast;
    private Granite.Toast error_toast;
    private ConversationList conversation_list;
    private MessageList message_list;

    public bool is_session_started { get; private set; default = false; }
    public signal void session_started ();

    public const string ACTION_GROUP_PREFIX = "win";
    public const string ACTION_PREFIX = ACTION_GROUP_PREFIX + ".";
    public const string ACTION_COMPOSE_MESSAGE = "compose_message";
    public const string ACTION_REFRESH = "refresh";
    public const string ACTION_REPLY = "reply";
    public const string ACTION_REPLY_ALL = "reply-all";
    public const string ACTION_FORWARD = "forward";
    public const string ACTION_PRINT = "print";
    public const string ACTION_MODIFY = "modify";
    public const string ACTION_MARK_READ = "mark-read";
    public const string ACTION_MARK_STAR = "mark-star";
    public const string ACTION_MARK_UNREAD = "mark-unread";
    public const string ACTION_MARK_UNSTAR = "mark-unstar";
    public const string ACTION_ARCHIVE = "archive";
    public const string ACTION_MOVE = "move";
    public const string ACTION_MOVE_TO_TRASH = "trash";
    public const string ACTION_FULLSCREEN = "full-screen";
    public const string ACTION_PREVIOUS_MESSAGE = "previous-message";
    public const string ACTION_NEXT_MESSAGE = "next-message";

    public static Gee.MultiMap<string, string> action_accelerators = new Gee.HashMultiMap<string, string> ();

    private const ActionEntry[] ACTION_ENTRIES = {
        {ACTION_COMPOSE_MESSAGE, action_compose },
        {ACTION_REFRESH, on_refresh },
        {ACTION_REPLY, action_compose, "s" },
        {ACTION_REPLY_ALL, action_compose, "s" },
        {ACTION_FORWARD, action_compose, "s" },
        {ACTION_PRINT, on_print, "s" },
        {ACTION_MODIFY, null }, // Stores enabled state only
        {ACTION_MARK_READ, on_mark_read },
        {ACTION_MARK_STAR, on_mark_star },
        {ACTION_MARK_UNREAD, on_mark_unread },
        {ACTION_MARK_UNSTAR, on_mark_unstar },
        {ACTION_ARCHIVE, action_move },
        {ACTION_MOVE, action_move, "s" },
        {ACTION_MOVE_TO_TRASH, action_move },
        {ACTION_FULLSCREEN, on_fullscreen },
        {ACTION_PREVIOUS_MESSAGE, on_previous_message },
        {ACTION_NEXT_MESSAGE, on_next_message },
    };

    public MainWindow (Gtk.Application application) {
        Object (
            application: application,
            height_request: 600,
            icon_name: "com.oculusdesktop.mail",
            width_request: 800,
            title: _("Mail")
        );
    }

    static construct {
        action_accelerators[ACTION_COMPOSE_MESSAGE] = "<Control>N";
        action_accelerators[ACTION_REFRESH] = "F12";
        action_accelerators[ACTION_REPLY + "::"] = "<Control>R";
        action_accelerators[ACTION_REPLY_ALL + "::"] = "<Control><Shift>R";
        action_accelerators[ACTION_FORWARD + "::"] = "<Ctrl><Shift>F";
        action_accelerators[ACTION_MARK_READ] = "<Ctrl><Shift>i";
        action_accelerators[ACTION_MARK_STAR] = "<Ctrl>l";
        action_accelerators[ACTION_MARK_UNREAD] = "<Ctrl><Shift>u";
        action_accelerators[ACTION_MARK_UNSTAR] = "<Ctrl><Shift>l";
        action_accelerators[ACTION_ARCHIVE] = "<Ctrl><Shift>a";
        action_accelerators[ACTION_MOVE_TO_TRASH] = "Delete";
        action_accelerators[ACTION_MOVE_TO_TRASH] = "BackSpace";
        action_accelerators[ACTION_FULLSCREEN] = "F11";
        action_accelerators[ACTION_PREVIOUS_MESSAGE] = "<Alt>Left";
        action_accelerators[ACTION_NEXT_MESSAGE] = "<Alt>Right";
    }

    construct {
        add_action_entries (ACTION_ENTRIES, this);
        get_action (ACTION_COMPOSE_MESSAGE).set_enabled (false);

        foreach (var action in action_accelerators.get_keys ()) {
            ((Gtk.Application) GLib.Application.get_default ()).set_accels_for_action (
                ACTION_PREFIX + action,
                action_accelerators[action].to_array ()
            );
        }

        folders_list_view = new FolderList ();
        conversation_list = new ConversationList ();

        message_list = new MessageList ();

        var view_overlay = new Gtk.Overlay () {
            hexpand = true,
            vexpand = true,
            child = message_list
        };

        move_toast = new Granite.Toast ("");
        move_toast.set_default_action (_("Undo"));
        view_overlay.add_overlay (move_toast);

        move_toast.default_action.connect (() => {
            MoveOperation.undo_last_move ();
        });

        error_toast = new Granite.Toast ("");
        view_overlay.add_overlay (error_toast);

        var message_overlay = new Granite.OverlayBar (view_overlay) {
            visible = false
        };

        message_list.hovering_over_link.connect ((label, url) => {
            var hover_url = url != null ? GLib.Uri.unescape_string (url) : null;

            if (hover_url == null) {
                message_overlay.visible = false;
            } else {
                message_overlay.label = hover_url;
                message_overlay.visible = true;
            }
        });

        paned_start = new Gtk.Paned (Gtk.Orientation.HORIZONTAL) {
            start_child = folders_list_view,
            resize_start_child = false,
            shrink_start_child = false,
            end_child = conversation_list,
            resize_end_child = true,
            shrink_end_child = false
        };

        paned_end = new Gtk.Paned (Gtk.Orientation.HORIZONTAL) {
            start_child = paned_start,
            resize_start_child = false,
            shrink_start_child = false,
            end_child = view_overlay,
            resize_end_child = true,
            shrink_end_child = false
        };

        var welcome_view = new Mail.WelcomeView ();

        // The AI Inbox takes the place of the list and the message. The sidebar moves between the two pages.
        unowned var ai_service = AiInbox.Service.get_default ();
        ai_view = new AiInbox.View (ai_service);
        ai_paned = new Gtk.Paned (Gtk.Orientation.HORIZONTAL) {
            resize_start_child = false,
            shrink_start_child = false,
            end_child = ai_view,
            resize_end_child = true,
            shrink_end_child = false
        };

        var placeholder_stack = new Gtk.Stack ();
        placeholder_stack.add_named (paned_end, "mail");
        placeholder_stack.add_named (welcome_view, "welcome");
        placeholder_stack.add_named (ai_paned, "ai");

        child = placeholder_stack;

        // Stained Glass lets the window be see-through; each pane paints what is under its header bar
        add_css_class ("glass");

        // Each pane has its own header bar, so the window itself draws none
        titlebar = new Gtk.Grid () {
            visible = false
        };

        var size_group = new Gtk.SizeGroup (Gtk.SizeGroupMode.VERTICAL);
        size_group.add_widget (folders_list_view.header_bar);
        size_group.add_widget (conversation_list.search_header);
        size_group.add_widget (message_list.headerbar);
        size_group.add_widget (ai_view.header_bar);

        var settings = new GLib.Settings ("com.oculusdesktop.mail");
        settings.bind ("paned-start-position", paned_start, "position", SettingsBindFlags.DEFAULT);
        settings.bind ("paned-end-position", paned_end, "position", SettingsBindFlags.DEFAULT);

        folders_list_view.folder_selected.connect ((folders) => {
            // Picking a folder gives up on a message still being found
            opening++;
            ai_view.opening = false;
            stop_stepping ();
            show_mail ();
            conversation_list.open_folder.begin (folders);
        });
        folders_list_view.ai_inbox_selected.connect (() => {
            stop_stepping ();
            show_ai_inbox ();
        });
        ai_view.open_message.connect ((message) => open_messages (one (message)));
        ai_view.open_todo.connect (open_messages);
        stop_stepping ();
        settings.bind ("paned-start-position", ai_paned, "position", SettingsBindFlags.DEFAULT);
        // Seen on screen is what lets it update on battery: the window being minimized or behind a tab does not count
        notify["suspended"].connect (update_ai_visible);
        placeholder_stack.notify["visible-child"].connect (update_ai_visible);

        conversation_list.conversation_selected.connect (message_list.set_conversation);
        conversation_list.conversation_selected.connect (on_conversation_selected);
        message_list.use_mail_tools (new AskMail (conversation_list));
        message_list.ask_opening.connect (keep_column_widths);

        unowned Mail.Backend.Session session = Mail.Backend.Session.get_default ();

        var account_removed_handler = session.account_removed.connect (() => {
            var accounts_left = session.get_accounts ();
            if (accounts_left.size == 0) {
                get_action (ACTION_COMPOSE_MESSAGE).set_enabled (false);
            }
        });

        var account_added_handler = session.account_added.connect (() => {
            // The AI Inbox holds the sidebar while it is open, so it is not switched away from
            if (placeholder_stack.visible_child != ai_paned) {
                placeholder_stack.visible_child = paned_end;
            }
            get_action (ACTION_COMPOSE_MESSAGE).set_enabled (true);
        });

        session.start.begin ((obj, res) => {
            session.start.end (res);

            if (session.get_accounts ().size > 0) {
                if (placeholder_stack.visible_child != ai_paned) {
                    placeholder_stack.visible_child = paned_end;
                }
                get_action (ACTION_COMPOSE_MESSAGE).set_enabled (true);
            } else {
                show_mail ();
                placeholder_stack.visible_child = welcome_view;
                placeholder_stack.transition_type = Gtk.StackTransitionType.OVER_DOWN_UP;
            }

            is_session_started = true;
            session_started ();
        });

        close_request.connect (() => {
            save_window_state ();
            // The portal library still uses the window after this returns, so it is destroyed in a later turn
            ((Application)application).request_background.begin (() => Idle.add (() => {
                destroy ();
                return Source.REMOVE;
            }));

            return Gdk.EVENT_STOP;
        });

        ((Gtk.Widget) this).destroy.connect (() => {
            AiInbox.Service.get_default ().visible = false;
            session.disconnect (account_removed_handler);
            session.disconnect (account_added_handler);
        });
    }

    private void update_ai_visible () {
        var stack = (Gtk.Stack) child;
        AiInbox.Service.get_default ().visible = !suspended && stack.visible_child == ai_paned;
    }

    private void show_ai_inbox () {
        var stack = (Gtk.Stack) child;
        if (stack.visible_child != ai_paned) {
            paned_start.start_child = null;
            ai_paned.start_child = folders_list_view;
            stack.visible_child = ai_paned;
        }
        ai_view.update ();
    }

    private void show_mail () {
        var stack = (Gtk.Stack) child;
        if (stack.visible_child == ai_paned) {
            ai_paned.start_child = null;
            paned_start.start_child = folders_list_view;
            stack.visible_child = paned_end;
        }
    }

    // Counts the messages asked for, so that only the last one is acted on
    private uint opening = 0;

    // The messages being stepped through, when there are several, and which of them is shown
    private GenericArray<AiInbox.MessageRef>? steps = null;
    private uint step = 0;

    private static GenericArray<AiInbox.MessageRef> one (AiInbox.MessageRef message) {
        var messages = new GenericArray<AiInbox.MessageRef> ();
        messages.add (message);
        return messages;
    }

    // Shows the first of these, and offers the others when there are any
    public void open_messages (GenericArray<AiInbox.MessageRef> messages) {
        if (messages.length == 0) {
            return;
        }
        steps = messages.length > 1 ? messages : null;
        show_step (0);
        open_message.begin (messages[0]);
    }

    private void show_step (uint index) {
        step = index;
        get_action (ACTION_PREVIOUS_MESSAGE).set_enabled (steps != null && step > 0);
        get_action (ACTION_NEXT_MESSAGE).set_enabled (steps != null && step + 1 < steps.length);
        ///TRANSLATORS: Which of several messages is shown, e.g. "1 of 3"
        message_list.show_step (steps != null ? _("%u of %u").printf (step + 1, steps.length) : null);
    }

    private void on_previous_message () {
        show_step (step - 1);
        open_message.begin (steps[step]);
    }

    private void on_next_message () {
        show_step (step + 1);
        open_message.begin (steps[step]);
    }

    private void stop_stepping () {
        steps = null;
        show_step (0);
    }

    // Picking a conversation that holds none of the messages ends the stepping through them
    private void on_conversation_selected (Camel.FolderThreadNode? node) {
        if (node == null || steps == null) {
            return;
        }
        foreach (var message in steps.data) {
            if (holds (node, message.uid)) {
                return;
            }
        }
        stop_stepping ();
    }

    private static bool holds (Camel.FolderThreadNode node, string uid) {
#if HAS_CAMEL_3_58
        var info = (Camel.MessageInfo?) node.get_item ();
        unowned Camel.FolderThreadNode? child = (Camel.FolderThreadNode?) node.get_child ();
#else
        unowned var info = node.message;
        unowned Camel.FolderThreadNode? child = (Camel.FolderThreadNode?) node.child;
#endif /* HAS_CAMEL_3_58 */
        if (info != null && info.uid == uid) {
            return true;
        }
        while (child != null) {
            if (holds (child, uid)) {
                return true;
            }
#if HAS_CAMEL_3_58
            child = (Camel.FolderThreadNode?) child.get_next ();
#else
            child = (Camel.FolderThreadNode?) child.next;
#endif /* HAS_CAMEL_3_58 */
        }
        return false;
    }

    // The message is shown by itself as soon as it is found, and its folder is listed behind it
    private async void open_message (AiInbox.MessageRef message) {
        var asked = ++opening;
        ai_view.opening = true;
        // A window just opened must not go back to its saved folder over this
        folders_list_view.hold_saved_folder ();
        if (!is_session_started) {
            var handler = session_started.connect (() => Idle.add (open_message.callback));
            yield;
            disconnect (handler);
            if (asked != opening) {
                return;
            }
        }
        var found = yield AiInbox.Collector.locate (message);
        Mail.Backend.Account? account = null;
        foreach (var other in Mail.Backend.Session.get_default ().get_accounts ()) {
            if (other.service.uid == message.account_uid) {
                account = other;
            }
        }

        Camel.Folder? folder = null;
        if (found != null && account != null && asked == opening) {
            try {
                folder = yield ((Camel.Store) account.service).get_folder (found.folder, 0, Priority.DEFAULT, null);
            } catch (Error e) {
                debug ("Could not open the folder: %s", e.message);
            }
        }
        if (asked != opening) {
            return;
        }
        ai_view.opening = false;
        show_mail ();

        if (folder != null) {
            folders_list_view.highlight (found.account_uid, found.folder);
            var listed = conversation_list.is_listed (account, found.folder);
            var shown = false;
            var done = false;
            SourceFunc resume = open_message.callback;
            var waiting = false;
            conversation_list.show_message.begin (account, found.folder, found.uid, (obj, res) => {
                shown = conversation_list.show_message.end (res);
                done = true;
                if (waiting) {
                    Idle.add ((owned) resume);
                }
            });
            // Listing has begun, and emptied the message pane
            if (!done && !listed) {
                message_list.show_alone (folder, found.uid);
                message_list.expand_message (found.uid);
            }
            if (!done) {
                waiting = true;
                yield;
            }
            if (asked != opening) {
                return;
            }
            if (shown) {
                message_list.expand_message (found.uid);
                return;
            }
        }
        // Opening the saved folder is a pick as far as the list knows, but the other messages are still wanted
        var kept = steps;
        folders_list_view.restore_saved_folder ();
        if (kept != null) {
            steps = kept;
            show_step (step);
        }
        error_toast.title = _("That message has been moved or deleted");
        error_toast.send_notification ();
    }

    // A paned narrows its first child down to the minimum before the window has grown for the panel. Asking for the
    // current widths as the minimum makes the window grow instead; the request is dropped once the panel is out.
    private void keep_column_widths () {
        if (is_maximized () || is_fullscreen ()) {
            return;
        }

        folders_list_view.width_request = folders_list_view.get_width ();
        conversation_list.width_request = conversation_list.get_width ();
        Timeout.add (500, () => {
            folders_list_view.width_request = -1;
            conversation_list.width_request = -1;
            return Source.REMOVE;
        });
    }

    private void on_refresh () {
        conversation_list.refresh_folder.begin ();
    }

    private void on_mark_read () {
        conversation_list.mark_read_selected_messages ();
        get_action (ACTION_MARK_READ).set_enabled (false);
        get_action (ACTION_MARK_UNREAD).set_enabled (true);
    }

    private void on_mark_star () {
        conversation_list.mark_star_selected_messages ();
        get_action (ACTION_MARK_STAR).set_enabled (false);
        get_action (ACTION_MARK_UNSTAR).set_enabled (true);
    }

    private void on_mark_unread () {
        conversation_list.mark_unread_selected_messages ();
        get_action (ACTION_MARK_UNREAD).set_enabled (false);
        get_action (ACTION_MARK_READ).set_enabled (true);
    }

    private void on_mark_unstar () {
        conversation_list.mark_unstar_selected_messages ();
        get_action (ACTION_MARK_UNSTAR).set_enabled (false);
        get_action (ACTION_MARK_STAR).set_enabled (true);
    }

    private void action_compose (SimpleAction action, Variant? parameter) {
        switch (action.name) {
            case ACTION_COMPOSE_MESSAGE:
                new Composer ().present ();
                break;
            case ACTION_REPLY:
                message_list.compose.begin (Composer.Type.REPLY, parameter);
                break;
            case ACTION_REPLY_ALL:
                message_list.compose.begin (Composer.Type.REPLY_ALL, parameter);
                break;
            case ACTION_FORWARD:
                message_list.compose.begin (Composer.Type.FORWARD, parameter);
                break;
        }
    }

    private void on_print (SimpleAction action, Variant? parameter) {
        message_list.print (parameter);
    }

    private void action_move (SimpleAction action, Variant? parameter) {
        switch (action.name) {
            case ACTION_ARCHIVE:
                conversation_list.move_selected_messages.begin (MoveOperation.MoveType.ARCHIVE, null, (obj, res) => {
                    string error_message;
                    var result = conversation_list.move_selected_messages.end (res, out error_message);
                    if (result > 0) {
                        move_toast.title = ngettext ("Message Archived", "Messages Archived", result);
                        move_toast.send_notification ();
                    } else if (error_message != "") {
                        send_error_message (
                            _("Couldn't archive message"),
                            error_message,
                            "mail-archive"
                        );
                    }
                });
                break;

            case ACTION_MOVE:
                conversation_list.move_selected_messages.begin (MoveOperation.MoveType.MOVE, parameter, (obj, res) => {
                    string error_message;
                    var result = conversation_list.move_selected_messages.end (res, out error_message);
                    if (result > 0) {
                        move_toast.title = ngettext ("Message Moved", "Messages Moved", result);
                        move_toast.send_notification ();
                    } else if (error_message != "") {
                        send_error_message (
                            _("Couldn't move message"),
                            error_message,
                            "mail-move"
                        );
                    }
                });
                break;

            case ACTION_MOVE_TO_TRASH:
                conversation_list.move_selected_messages.begin (MoveOperation.MoveType.TRASH, null, (obj, res) => {
                    string error_message;
                    var result = conversation_list.move_selected_messages.end (res, out error_message);
                    if (result > 0) {
                        move_toast.title = ngettext ("Message Deleted", "Messages Deleted", result);
                        move_toast.send_notification ();
                    } else if (error_message != "") {
                        send_error_message (
                            _("Couldn't delete message"),
                            error_message,
                            "edit-delete"
                        );
                    }
                });
                break;
        }
    }

    private void on_fullscreen () {
        if (fullscreened) {
            message_list.headerbar.show_title_buttons = true;
            folders_list_view.header_bar.show_title_buttons = true;
            unfullscreen ();
        } else {
            message_list.headerbar.show_title_buttons = false;
            folders_list_view.header_bar.show_title_buttons = false;
            fullscreen ();
        }
    }

    private SimpleAction? get_action (string name) {
        return (SimpleAction) lookup_action (name);
    }

    public static void send_error_message (string title, string description, string? icon_name = null, string? error_details = null) {
        // Not the active window: that can be a composer about to close, which would leave this behind the main window
        // while still blocking it
        var application = (Gtk.Application) GLib.Application.get_default ();
        Gtk.Window? parent = application.active_window;
        foreach (unowned var window in application.get_windows ()) {
            if (window is MainWindow) {
                parent = window;
                break;
            }
        }

        var dialog = new Granite.MessageDialog (
            title,
            description,
            new ThemedIcon ("dialog-error")
        ) {
            modal = true,
            transient_for = parent
        };

        if (icon_name != null) {
            dialog.image_icon = new ThemedIcon (icon_name);
            dialog.badge_icon = new ThemedIcon ("dialog-error");
        }

        if (error_details != null) {
            dialog.show_error_details (error_details);
        }

        dialog.present ();
        dialog.response.connect (dialog.destroy);
    }

    public void save_window_state () {
        Mail.Application.settings.set_boolean ("window-maximized", maximized);

        if (!maximized && !fullscreened) {
            // The default size follows resizing. get_width () leaves out the frame's border, where GTK draws one.
            int width, height;
            get_default_size (out width, out height);
            Mail.Application.settings.set ("window-size", "(ii)", width, height);
        }
    }
}
