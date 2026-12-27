// -*- Mode: vala; indent-tabs-mode: nil; tab-width: 4 -*-
/*-
 * Copyright (c) 2017 elementary LLC. (https://elementary.io)
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 3 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the
 * Free Software Foundation, Inc., 59 Temple Place - Suite 330,
 * Boston, MA 02111-1307, USA.
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.ConversationList : Gtk.Box {
    public signal void conversation_selected (Camel.FolderThreadNode? node);

    private const int MARK_READ_TIMEOUT_SECONDS = 5;
    private const int NEEDS_REPLY_LIMIT = 12;
    private const int ADD_AT_A_TIME = 500;

    public Gee.Map<Backend.Account, Camel.FolderInfo?> folder_info_per_account { get; private set; }
    public Gee.HashMap<string, Camel.Folder> folders { get; private set; }
    public Gee.HashMap<string, Camel.FolderInfoFlags> folder_info_flags { get; private set; }
    public Gtk.HeaderBar search_header { get; private set; }

    private GLib.Cancellable? cancellable = null;
    private Gee.HashMap<string, Camel.FolderThread> threads;
    private Gee.HashMap<string, ConversationItemModel> conversations;
    private ConversationListStore list_store;
    private Gtk.SingleSelection selection;
    private Gtk.ListView list_view;
    private Gtk.SearchEntry search_entry;
    private bool emptying_search = false;
    // Every conversation is listed, whatever the filters say, until the next folder is opened
    private bool unfiltered = false;
    private Granite.SwitchModelButton hide_read_switch;
    private Granite.SwitchModelButton hide_unstarred_switch;
    private Gtk.MenuButton filter_button;
    private Gtk.Stack refresh_stack;
    // Shown over the list while it has nothing in it, to say whether messages are still coming
    private Gtk.Box placeholder;
    private Gtk.Spinner placeholder_spinner;
    private Gtk.Label placeholder_label;
    private uint loading = 0;
    private uint refreshing = 0;

    private uint mark_read_timeout_id = 0;
    private GLib.Cancellable needs_reply_cancellable = new GLib.Cancellable ();

    construct {
        // A folder opened before its server had answered shows what is saved. Ask for the rest once it has.
        Backend.Session.get_default ().account_connected.connect (on_account_connected);

        width_request = 204; // the narrowest the GTK 3 search bar let this pane get
        orientation = VERTICAL;
        add_css_class (Granite.STYLE_CLASS_VIEW);
        Marble.Flat.page (this);

        conversations = new Gee.HashMap<string, ConversationItemModel> ();
        folders = new Gee.HashMap<string, Camel.Folder> ();
        folder_info_flags = new Gee.HashMap<string, Camel.FolderInfoFlags> ();
        threads = new Gee.HashMap<string, Camel.FolderThread> ();
        list_store = new ConversationListStore ();
        list_store.set_filter_func (filter_function);

        selection = new Gtk.SingleSelection (list_store) {
            autoselect = false,
            can_unselect = false
        };

        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((object) => {
            var row = new ConversationListItem ();
            row.select.connect (on_row_select);
            row.activated.connect (on_row_activated);
            ((Gtk.ListItem) object).child = row;
        });
        factory.bind.connect ((object) => {
            var list_item = (Gtk.ListItem) object;
            ((ConversationListItem) list_item.child).bind_model ((ConversationItemModel) list_item.item);
        });
        factory.unbind.connect ((object) => {
            ((ConversationListItem) ((Gtk.ListItem) object).child).unbind_model ();
        });

        list_view = new Gtk.ListView (selection, factory);
        list_view.add_css_class ("conversation-list");

        var application_instance = (Gtk.Application) GLib.Application.get_default ();

        search_entry = new Gtk.SearchEntry () {
            hexpand = true,
            placeholder_text = _("Search Mail"),
            valign = Gtk.Align.CENTER
        };

        hide_read_switch = new Granite.SwitchModelButton (_("Hide read conversations"));
        hide_unstarred_switch = new Granite.SwitchModelButton (_("Hide unstarred conversations"));

        var filter_menu_popover_box = new Gtk.Box (VERTICAL, 0) {
            margin_bottom = 3,
            margin_top = 3
        };
        filter_menu_popover_box.append (hide_read_switch);
        filter_menu_popover_box.append (hide_unstarred_switch);

        var filter_popover = new Gtk.Popover () {
            child = filter_menu_popover_box
        };

        filter_button = new Gtk.MenuButton () {
            icon_name = "mail-filter-symbolic",
            popover = filter_popover,
            tooltip_text = _("Filter Conversations"),
            valign = Gtk.Align.CENTER
        };

        // The buttons sit in the title widget, so the entry gets all the width they leave
        var header_box = new Gtk.Box (HORIZONTAL, 6) {
            hexpand = true
        };
        header_box.append (search_entry);
        header_box.append (build_plain_words_search ());
        header_box.append (filter_button);

        search_header = new Gtk.HeaderBar () {
            show_title_buttons = false,
            title_widget = header_box
        };
        search_header.add_css_class (Granite.STYLE_CLASS_FLAT);
        search_header.add_css_class ("conversation-list-header");

        var scrolled_window = new Gtk.ScrolledWindow () {
            hscrollbar_policy = Gtk.PolicyType.NEVER,
            width_request = 158,
            hexpand = true,
            vexpand = true,
            child = list_view
        };

        placeholder_spinner = new Gtk.Spinner () {
            halign = Gtk.Align.CENTER
        };

        placeholder_label = new Gtk.Label ("") {
            justify = Gtk.Justification.CENTER,
            wrap = true
        };
        placeholder_label.add_css_class (Granite.CssClass.DIM);

        placeholder = new Gtk.Box (VERTICAL, 6) {
            halign = Gtk.Align.CENTER,
            valign = Gtk.Align.CENTER,
            margin_start = 12,
            margin_end = 12,
            can_target = false,
            visible = false
        };
        placeholder.append (placeholder_spinner);
        placeholder.append (placeholder_label);

        var list_overlay = new Gtk.Overlay () {
            child = scrolled_window
        };
        list_overlay.add_overlay (placeholder);
        list_store.items_changed.connect (update_placeholder);

        var refresh_button = new Gtk.Button.from_icon_name ("view-refresh-symbolic") {
            action_name = MainWindow.ACTION_PREFIX + MainWindow.ACTION_REFRESH
        };

        refresh_button.tooltip_markup = Granite.markup_accel_tooltip (
            application_instance.get_accels_for_action (refresh_button.action_name),
            _("Fetch new messages")
        );

        var refresh_spinner = new Gtk.Spinner () {
            spinning = true,
            halign = Gtk.Align.CENTER,
            valign = Gtk.Align.CENTER,
            tooltip_text = _("Fetching new messages…")
        };

        refresh_stack = new Gtk.Stack () {
            transition_type = Gtk.StackTransitionType.CROSSFADE
        };
        refresh_stack.add_named (refresh_button, "button");
        refresh_stack.add_named (refresh_spinner, "spinner");
        refresh_stack.visible_child = refresh_button;

        var move_spinner = new Gtk.Spinner () {
            spinning = true,
            halign = Gtk.Align.CENTER,
            valign = Gtk.Align.CENTER,
            visible = false
        };
        MoveOperation.bind_spinner (move_spinner);

        var conversation_action_bar = new Gtk.ActionBar ();
        conversation_action_bar.pack_start (refresh_stack);
        conversation_action_bar.pack_end (move_spinner);
        conversation_action_bar.pack_end (build_needs_reply_hints ());
        conversation_action_bar.add_css_class (Granite.STYLE_CLASS_FLAT);

        list_overlay.add_css_class (Granite.STYLE_CLASS_BACKGROUND);
        conversation_action_bar.add_css_class (Granite.STYLE_CLASS_BACKGROUND);

        append (search_header);
        append (list_overlay);
        append (conversation_action_bar);

        search_entry.search_changed.connect (() => {
            // Not when show_message () empties it: it loads the folder itself
            if (!emptying_search) {
                load_folder.begin (folder_info_per_account);
            }
        });

        selection.notify["selected-item"].connect (on_selection_changed);

        // Enter or a double click
        list_view.activate.connect ((position) => {
            start_mark_read_timeout ((ConversationItemModel) list_store.get_item (position));
        });

        var key_controller = new Gtk.EventControllerKey ();
        key_controller.key_released.connect ((keyval) => {
            if (keyval != Gdk.Key.Menu) {
                return;
            }

            // The focus is on the list's own row, around ours
            var focus = get_root ().get_focus ();
            var row = focus != null ? focus.get_first_child () as ConversationListItem : null;
            if (row != null) {
                row.popup_menu_at_side ();
            }
        });
        list_view.add_controller (key_controller);

        var settings = new GLib.Settings ("com.oculusdesktop.mail");
        settings.bind ("hide-read-conversations", hide_read_switch, "active", DEFAULT);
        settings.bind ("hide-unstarred-conversations", hide_unstarred_switch, "active", DEFAULT);

        hide_read_switch.toggled.connect (() => load_folder.begin (folder_info_per_account));
        hide_unstarred_switch.toggled.connect (() => load_folder.begin (folder_info_per_account));
    }

    private void on_row_select (ConversationListItem row) {
        var index = list_store.get_index_of (row.model);
        if (index >= 0) {
            selection.selected = index;
        }
    }

    private void on_row_activated (ConversationListItem row) {
        var item = row.model;
        on_row_select (row);
        start_mark_read_timeout (item);
    }

    private void start_mark_read_timeout (ConversationItemModel? item) {
        if (mark_read_timeout_id != 0) {
            GLib.Source.remove (mark_read_timeout_id);
            mark_read_timeout_id = 0;
        }

        if (item != null && item.unread) {
            mark_read_timeout_id = GLib.Timeout.add_seconds (MARK_READ_TIMEOUT_SECONDS, () => {
                set_thread_flag (item.node, Camel.MessageFlags.SEEN);

                mark_read_timeout_id = 0;
                return Source.REMOVE;
            });
        }
    }

    private void on_selection_changed () {
        // Nothing is selected when the selected conversation leaves the list. What is shown stays until load_folder () or
        // another selection replaces it.
        var item = (ConversationItemModel?) selection.selected_item;
        if (item == null) {
            return;
        }

        var window = (Gtk.ApplicationWindow) get_root ();
        ((SimpleAction) window.lookup_action (MainWindow.ACTION_MARK_READ)).set_enabled (item.unread);
        ((SimpleAction) window.lookup_action (MainWindow.ACTION_MARK_UNREAD)).set_enabled (!item.unread);
        ((SimpleAction) window.lookup_action (MainWindow.ACTION_MARK_STAR)).set_enabled (!item.flagged);
        ((SimpleAction) window.lookup_action (MainWindow.ACTION_MARK_UNSTAR)).set_enabled (item.flagged);
        conversation_selected (item.node);
        // The arrow keys select too, and what is shown counts as read
        start_mark_read_timeout (item);
    }

    private void select_row_at_index (uint index) {
        if (index >= list_store.get_n_items ()) {
            return;
        }

        list_view.scroll_to (index, Gtk.ListScrollFlags.FOCUS | Gtk.ListScrollFlags.SELECT, null);
        start_mark_read_timeout ((ConversationItemModel) list_store.get_item (index));
    }

    // The list allows one selected conversation
    private ConversationItemModel[] get_selected_items () {
        ConversationItemModel[] items = {};
        var item = (ConversationItemModel?) selection.selected_item;
        if (item != null) {
            items += item;
        }
        return items;
    }

    // Lists what is there now and lets the rows show what changed
    private void update_list () {
        // The list view holds on to its first row, which would leave new mail just above the top of the list
        var at_top = list_view.vadjustment.value <= 0;
        list_store.update ();
        if (at_top && list_store.get_n_items () > 0) {
            list_view.scroll_to (0, Gtk.ListScrollFlags.NONE, null);
        }

        for (uint i = 0; i < list_store.get_n_items (); i++) {
            ((ConversationItemModel) list_store.get_item (i)).changed ();
        }
    }

    // A button next to the filter that takes a question in plain words and puts the search it turns into in the search entry,
    // where it can be read and changed before (and after) it is used. Nothing of it is shown while AI is off.
    private Gtk.Widget build_plain_words_search () {
        var models = new Marble.ModelsClient ();
        var question_entry = new Gtk.Entry () {
            placeholder_text = _("For example, the invoice from last spring"),
            width_request = 300
        };
        var note = new Gtk.Label (_("Describe the message in your own words. A model that runs on this computer turns it into a search, which is then shown in the search box.")) {
            max_width_chars = 40,
            wrap = true,
            xalign = 0
        };
        note.add_css_class (Granite.CssClass.DIM);
        var status = new Gtk.Label ("") {
            max_width_chars = 40,
            use_markup = false,
            wrap = true,
            xalign = 0,
            visible = false
        };
        var spinner = new Gtk.Spinner () {
            visible = false
        };

        var box = new Gtk.Box (VERTICAL, 6) {
            margin_top = 12,
            margin_bottom = 12,
            margin_start = 12,
            margin_end = 12
        };
        box.append (note);
        box.append (question_entry);
        box.append (spinner);
        box.append (status);

        var popover = new Gtk.Popover () {
            child = box,
            has_arrow = false
        };

        var button = new Gtk.MenuButton () {
            icon_name = "ai-ask-symbolic",
            popover = popover,
            tooltip_text = _("Search in your own words"),
            valign = Gtk.Align.CENTER
        };

        Cancellable? asking = null;
        question_entry.activate.connect (() => {
            var question = question_entry.text.strip ();
            if (question == "") {
                return;
            }

            if (asking != null) {
                asking.cancel ();
            }
            var cancel = new Cancellable ();
            asking = cancel;
            status.visible = false;
            spinner.visible = true;
            spinner.start ();
            question_entry.sensitive = false;

            SearchAssistant.translate.begin (models, question, cancel, (obj, res) => {
                spinner.stop ();
                spinner.visible = false;
                question_entry.sensitive = true;
                if (cancel.is_cancelled ()) {
                    return;
                }

                string? search = null;
                string problem = _("That could not be turned into a search. Try other words.");
                try {
                    search = SearchAssistant.translate.end (res);
                } catch (Marble.ModelsError e) {
                    if (e is Marble.ModelsError.NO_MODEL) {
                        problem = _("No chat model is installed. Add one in Settings, AI.");
                    } else {
                        problem = _("The model could not be reached.");
                    }
                } catch (Error e) {
                    warning ("Plain words search failed: %s", e.message);
                }

                if (search == null) {
                    status.label = problem;
                    status.visible = true;
                    return;
                }

                // The search box takes it from here, and searches as it does for anything typed there
                search_entry.text = search;
                search_entry.grab_focus ();
                search_entry.set_position (-1);
                question_entry.text = "";
                popover.popdown ();
            });
        });

        var gate = Marble.AiGate.get_default ();
        gate.bind_property ("available", button, "visible", BindingFlags.SYNC_CREATE);
        gate.notify["available"].connect (() => {
            if (!gate.available) {
                if (asking != null) {
                    asking.cancel ();
                }
                popover.popdown ();
            }
        });

        return button;
    }

    // The folders that are open, by account, as they are now
    public Gee.HashMap<string, Camel.Folder> open_folders () {
        var copy = new Gee.HashMap<string, Camel.Folder> ();
        lock (folders) {
            copy.set_all (folders);
        }
        return copy;
    }

    // The uids of the conversation a message belongs to, oldest first, or none when it is not in one that is loaded.
    public GenericArray<string> thread_uids (string service_uid, string uid) {
        var found = new GenericArray<string> ();
        if (!threads.has_key (service_uid)) {
            return found;
        }

#if HAS_CAMEL_3_58
        unowned Camel.FolderThreadNode? root = threads[service_uid].get_tree ();
#else
        unowned Camel.FolderThreadNode? root = threads[service_uid].tree;
#endif /* HAS_CAMEL_3_58 */
        while (root != null) {
            var uids = new GenericArray<string> ();
            collect_uids (root, uids);
            bool has = false;
            for (int i = 0; i < uids.length; i++) {
                has = has || uids[i] == uid;
            }
            if (has) {
                return uids;
            }
#if HAS_CAMEL_3_58
            root = root.get_next ();
#else
            root = root.next;
#endif /* HAS_CAMEL_3_58 */
        }
        return found;
    }

    private static void collect_uids (Camel.FolderThreadNode node, GenericArray<string> into) {
#if HAS_CAMEL_3_58
        unowned Camel.MessageInfo? own = (Camel.MessageInfo?) node.get_item ();
#else
        unowned Camel.MessageInfo? own = node.message;
#endif /* HAS_CAMEL_3_58 */
        if (own != null) {
            into.add (own.uid);
        }
#if HAS_CAMEL_3_58
        for (unowned Camel.FolderThreadNode? child = node.get_child (); child != null; child = child.get_next ()) {
#else
        for (unowned Camel.FolderThreadNode? child = node.child; child != null; child = child.next) {
#endif /* HAS_CAMEL_3_58 */
            collect_uids (child, into);
        }
    }

    // The newest message of a conversation, the one a reply would answer. The node's own siblings are other conversations and
    // are not looked at: only the node and its replies are.
    private static unowned Camel.MessageInfo? get_latest_message (Camel.FolderThreadNode? node) {
        if (node == null) {
            return null;
        }

#if HAS_CAMEL_3_58
        unowned Camel.MessageInfo? latest = (Camel.MessageInfo?) node.get_item ();
        for (unowned Camel.FolderThreadNode? child = node.get_child (); child != null; child = child.get_next ()) {
#else
        unowned Camel.MessageInfo? latest = node.message;
        for (unowned Camel.FolderThreadNode? child = node.child; child != null; child = child.next) {
#endif /* HAS_CAMEL_3_58 */
            unowned Camel.MessageInfo? other = get_latest_message (child);
            if (other != null && (latest == null || other.date_sent > latest.date_sent)) {
                latest = other;
            }
        }
        return latest;
    }

    // "Needs a reply" hints. The button opens a list that is filled when the person asks for it, from the newest conversations
    // in the list. Each hint is a line of text that opens its conversation when it is clicked, as the conversation would be
    // opened from the list. Nothing is sent, moved, deleted or marked. Nothing of it is shown while AI is off.
    private Gtk.Widget build_needs_reply_hints () {
        var models = new Marble.ModelsClient ();

        var note = new Gtk.Label (_("A model that runs on this computer reads the newest conversations and points out the ones that may be waiting for your answer. It only suggests: it never sends, moves or deletes anything, and it can be wrong.")) {
            max_width_chars = 44,
            wrap = true,
            xalign = 0
        };
        note.add_css_class (Granite.CssClass.DIM);

        var check_button = new Gtk.Button.with_label (_("Look for conversations that need a reply"));
        var spinner = new Gtk.Spinner () {
            visible = false
        };
        var status = new Gtk.Label ("") {
            max_width_chars = 44,
            use_markup = false,
            wrap = true,
            xalign = 0,
            visible = false
        };
        var hints = new Gtk.ListBox () {
            selection_mode = Gtk.SelectionMode.NONE,
            visible = false
        };

        var box = new Gtk.Box (VERTICAL, 6) {
            margin_top = 12,
            margin_bottom = 12,
            margin_start = 12,
            margin_end = 12,
            width_request = 340
        };
        box.append (note);
        box.append (check_button);
        box.append (spinner);
        box.append (status);
        box.append (hints);

        var popover = new Gtk.Popover () {
            child = box,
            has_arrow = false
        };

        var button = new Gtk.MenuButton () {
            icon_name = "mail-reply-sender-symbolic",
            popover = popover,
            direction = Gtk.ArrowType.UP,
            tooltip_text = _("Conversations that may need a reply"),
            valign = Gtk.Align.CENTER
        };

        hints.row_activated.connect ((row) => {
            var item = row.get_data<ConversationItemModel> ("conversation");
            for (uint i = 0; i < list_store.get_n_items (); i++) {
                if (list_store.get_item (i) == item) {
                    select_row_at_index (i);
                    popover.popdown ();
                    break;
                }
            }
        });

        needs_reply_cancellable.cancelled.connect (() => {
            hints.remove_all ();
            hints.visible = false;
            status.visible = false;
        });

        check_button.clicked.connect (() => {
            needs_reply_cancellable.cancel ();
            var cancel = new GLib.Cancellable ();
            needs_reply_cancellable = cancel;
            find_needs_reply.begin (models, cancel, hints, status, spinner, check_button);
        });

        var gate = Marble.AiGate.get_default ();
        gate.bind_property ("available", button, "visible", BindingFlags.SYNC_CREATE);
        gate.notify["available"].connect (() => {
            if (!gate.available) {
                needs_reply_cancellable.cancel ();
                popover.popdown ();
            }
        });

        return button;
    }

    private async void find_needs_reply (Marble.ModelsClient models, GLib.Cancellable cancel, Gtk.ListBox hints, Gtk.Label status,
                                         Gtk.Spinner spinner, Gtk.Button check_button) {
        check_button.sensitive = false;
        spinner.visible = true;
        spinner.start ();
        status.visible = false;

        // Which conversations are looked at: the newest ones that have not been answered, and not those that were written by
        // the person themself (sent, drafts, outbox)
        var wanted = new Gee.ArrayList<ConversationItemModel> ();
        var skip = Camel.FolderInfoFlags.TYPE_SENT | Camel.FolderInfoFlags.TYPE_DRAFTS | Camel.FolderInfoFlags.TYPE_OUTBOX;
        for (uint i = 0; i < list_store.get_n_items () && wanted.size < NEEDS_REPLY_LIMIT; i++) {
            var item = (ConversationItemModel) list_store.get_item (i);
            if (item.replied || item.replied_all || item.deleted || (item.folder_info_flags & skip) != 0) {
                continue;
            }
            wanted.add (item);
        }

        string? problem = null;
        int found = 0;
        try {
            var model = yield models.find_chat_model (cancel);
            int done = 0;
            var batch_items = new Gee.ArrayList<ConversationItemModel> ();
            var batch_texts = new string[0];
            for (int n = 0; n < wanted.size; n++) {
                var item = wanted[n];
                status.label = _("Reading %d of %d…").printf (++done, wanted.size);
                status.visible = true;

                var info = get_latest_message (item.node);
                Camel.MimeMessage? mime = null;
                if (info != null) {
                    try {
                        mime = yield info.summary.folder.get_message (info.uid, GLib.Priority.DEFAULT, cancel);
                    } catch (Error e) {
                        if (e is IOError.CANCELLED) {
                            throw e;
                        }
                    }
                }

                if (mime != null) {
                    var body = yield NeedsReply.read_text (mime, cancel);
                    var date = new DateTime.from_unix_local (info.date_sent != 0 ? info.date_sent : info.date_received);
                    batch_items.add (item);
                    batch_texts += NeedsReply.build_message (batch_texts.length + 1, info.from ?? "", info.subject ?? "",
                                                             date.format ("%x %R"), body);
                }

                // A few conversations go to the model in one request. What it answers is read for each one by itself.
                if (batch_items.size > 0 && (batch_items.size == NeedsReply.BATCH_SIZE || n == wanted.size - 1)) {
                    var verdicts = yield NeedsReply.check (models, model, batch_texts, cancel);
                    if (cancel.is_cancelled ()) {
                        return;
                    }
                    for (int k = 0; k < batch_items.size; k++) {
                        if (verdicts[k] != null) {
                            found++;
                            hints.append (build_hint_row (batch_items[k], verdicts[k]));
                        }
                    }
                    hints.visible = true;
                    batch_items.clear ();
                    batch_texts = new string[0];
                }
            }
        } catch (Marble.ModelsError.NO_MODEL e) {
            problem = _("No chat model is installed. Add one in Settings, AI.");
        } catch (IOError.CANCELLED e) {
            return;
        } catch (Error e) {
            warning ("Looking for conversations that need a reply failed: %s", e.message);
            problem = _("The model could not be reached.");
        }

        if (cancel.is_cancelled ()) {
            return;
        }

        spinner.stop ();
        spinner.visible = false;
        check_button.sensitive = true;
        status.label = problem ?? (found == 0 ? _("None of the newest conversations look like they need a reply.") : _("Click one to open it."));
        status.visible = true;
    }

    // Text only: the sender and subject are as the sender wrote them and are never read as markup
    private Gtk.Widget build_hint_row (ConversationItemModel item, string reason) {
        var title = new Gtk.Label (NeedsReply.one_line (item.subject, 80)) {
            ellipsize = Pango.EllipsizeMode.END,
            use_markup = false,
            xalign = 0
        };
        title.add_css_class ("title-4");
        var detail = new Gtk.Label (NeedsReply.one_line (reason != "" ? "%s: %s".printf (item.from, reason) : item.from, 120)) {
            ellipsize = Pango.EllipsizeMode.END,
            use_markup = false,
            xalign = 0
        };
        detail.add_css_class (Granite.CssClass.DIM);

        var row_box = new Gtk.Box (VERTICAL, 2) {
            margin_top = 6,
            margin_bottom = 6,
            margin_start = 6,
            margin_end = 6
        };
        row_box.append (title);
        row_box.append (detail);

        var row = new Gtk.ListBoxRow () {
            child = row_box
        };
        row.set_data<ConversationItemModel> ("conversation", item);
        return row;
    }

    private static void set_thread_flag (Camel.FolderThreadNode? node, Camel.MessageFlags flag) {
        if (node == null) {
            return;
        }

#if HAS_CAMEL_3_58
        weak Camel.MessageInfo? message = (Camel.MessageInfo?) node.get_item ();
        if (!(flag in (int)message.flags)) {
            message.set_flags (flag, ~0);
        }

        for (unowned Camel.FolderThreadNode? child = node.get_child (); child != null; child = child.get_next ()) {
#else
        if (!(flag in (int)node.message.flags)) {
            node.message.set_flags (flag, ~0);
        }

        for (unowned Camel.FolderThreadNode? child = node.child; child != null; child = child.next) {
#endif /* HAS_CAMEL_3_58 */
            set_thread_flag (child, flag);
        }
    }

    private void on_account_connected (Backend.Account account) {
        if (folder_info_per_account != null && folder_info_per_account.has_key (account)) {
            refresh_folder.begin (cancellable);
        }
    }

    private void update_placeholder () {
        var empty = list_store.get_n_items () == 0 && folder_info_per_account != null && folder_info_per_account.size > 0;
        placeholder.visible = empty;
        placeholder_spinner.spinning = empty && loading > 0;
        placeholder_spinner.visible = loading > 0;

        if (loading > 0) {
            placeholder_label.label = _("Loading messages…");
        } else if (search_entry.text.strip () != "" || hide_read_switch.active || hide_unstarred_switch.active) {
            placeholder_label.label = _("No Results");
        } else {
            placeholder_label.label = _("No Messages");
        }
    }

    // A folder shows what is on this computer at once, and then asks the server: one that was never fetched would
    // otherwise stay empty until the person pressed Refresh
    public async void open_folder (Gee.Map<Backend.Account, Camel.FolderInfo?> folder_info_per_account) {
        loading++;
        yield load_folder (folder_info_per_account);

        // Another folder, or a search, may have been opened while this one loaded
        if (this.folder_info_per_account == folder_info_per_account) {
            yield refresh_folder (cancellable);
        }

        loading--;
        update_placeholder ();
    }

    /**
     * Opens a folder and selects the conversation a message is in, showing every conversation if the person's filters
     * would leave it out. False when the folder or the message is not there.
     */
    public async bool show_message (Backend.Account account, string folder_full_name, string uid) {
        var folder_info = account.find_folder (folder_full_name);
        if (folder_info == null) {
            return false;
        }
        var map = new Gee.HashMap<Backend.Account, Camel.FolderInfo?> ();
        map[account] = folder_info;
        var view = map.read_only_view;

        // A folder that is already listed is not read again: a large one takes seconds
        if (is_listed (account, folder_full_name) && select_message (account.service.uid, uid)) {
            return true;
        }

        emptying_search = true;
        search_entry.text = "";
        emptying_search = false;
        for (int attempt = 0; attempt < 2; attempt++) {
            loading++;
            yield load_folder (view, attempt > 0);
            loading--;
            update_placeholder ();
            // Something else was opened meanwhile
            if (this.folder_info_per_account != view) {
                return true;
            }
            if (select_message (account.service.uid, uid)) {
                return true;
            }
        }
        return false;
    }

    // Whether this folder alone is what is listed, with no search over it
    public bool is_listed (Backend.Account account, string folder_full_name) {
        if (folder_info_per_account == null || folder_info_per_account.size != 1 || loading > 0 || search_entry.text.strip () != ""
            || !folder_info_per_account.has_key (account)) {
            return false;
        }
        var folder_info = folder_info_per_account[account];
        return folder_info != null && folder_info.full_name == folder_full_name;
    }

    private bool select_message (string service_uid, string uid) {
        var uids = thread_uids (service_uid, uid);
        for (uint i = 0; i < list_store.get_n_items () && uids.length > 0; i++) {
            var item = (ConversationItemModel) list_store.get_item (i);
#if HAS_CAMEL_3_58
            var own = ((Camel.MessageInfo?) item.node.get_item ()).uid;
#else
            var own = item.node.message.uid;
#endif /* HAS_CAMEL_3_58 */
            if (uids.find_with_equal_func (own, str_equal)) {
                selection.selected = i;
                select_row_at_index (i);
                return true;
            }
        }
        return false;
    }

    public async void load_folder (Gee.Map<Backend.Account, Camel.FolderInfo?> folder_info_per_account,
                                   bool unfiltered = false) requires (folder_info_per_account != null) {
        this.unfiltered = unfiltered;
        lock (this.folder_info_per_account) {
            this.folder_info_per_account = folder_info_per_account;
        }

        if (cancellable != null) {
            cancellable.cancel ();
        }

        conversation_selected (null);
        needs_reply_cancellable.cancel ();

        lock (conversations) {
            lock (folders) {
                lock (threads) {
                    conversations.clear ();
                    folders.clear ();
                    threads.clear ();

                    list_store.remove_all ();
                    // A list that was already empty says nothing when emptied, and would stay blank
                    if (loading > 0) {
                        update_placeholder ();
                    }

                    cancellable = new GLib.Cancellable ();

                    lock (this.folder_info_per_account) {
                        foreach (var folder_info_entry in this.folder_info_per_account) {
                            var current_account = folder_info_entry.key;
                            var current_folder_info = folder_info_entry.value;

                            if (current_folder_info == null) {
                                continue;
                            }

                            try {
                                var camel_store = (Camel.Store) current_account.service;

                                var folder = yield camel_store.get_folder (current_folder_info.full_name, 0, GLib.Priority.DEFAULT, cancellable);
                                folders[current_account.service.uid] = folder;

                                var info_flags = Utils.get_full_folder_info_flags (current_account.service, current_folder_info);
                                folder_info_flags[current_account.service.uid] = info_flags;

                                folder.changed.connect ((change_info) => folder_changed (change_info, current_account.service.uid, cancellable));

                                var search_result_uids = get_search_result_uids (current_account.service.uid);
                                if (search_result_uids != null) {
                                    var loading_cancellable = cancellable;
                                    var thread = yield build_thread (folder, search_result_uids);
                                    // Another folder may have been opened meanwhile
                                    if (loading_cancellable.is_cancelled ()) {
                                        return;
                                    }
                                    threads[current_account.service.uid] = thread;

#if HAS_CAMEL_3_58
                                    weak Camel.FolderThreadNode? child = thread.get_tree ();
#else
                                    weak Camel.FolderThreadNode? child = thread.tree;
#endif /* HAS_CAMEL_3_58 */
                                    int added = 0;
                                    while (child != null) {
                                        add_conversation_item (folder_info_flags[current_account.service.uid], child, thread, current_account.service.uid);
#if HAS_CAMEL_3_58
                                        child = child.get_next ();
#else
                                        child = child.next;
#endif /* HAS_CAMEL_3_58 */
                                        // A large folder is added in parts, so the window keeps drawing and answering
                                        if (++added % ADD_AT_A_TIME == 0 && child != null) {
                                            Idle.add (load_folder.callback);
                                            yield;
                                            if (loading_cancellable.is_cancelled ()) {
                                                return;
                                            }
                                            // The folder changed meanwhile, and all of it was added again from that
                                            if (threads[current_account.service.uid] != thread) {
                                                break;
                                            }
                                        }
                                    }
                                }
                            } catch (Error e) {
                                // We can cancel the operation
                                if (!(e is GLib.IOError.CANCELLED)) {
                                    critical (e.message);
                                }
                            }
                        }
                    }
                }
            }
        }

        update_list ();
        update_placeholder ();
    }

    // Threading tens of thousands of messages takes long enough to be felt, so it is done off the main loop
#if HAS_CAMEL_3_58
    private async Camel.FolderThread build_thread (Camel.Folder folder, GenericArray<weak string> uids) {
#else
    private async Camel.FolderThread build_thread (Camel.Folder folder, GenericArray<string> uids) {
#endif /* HAS_CAMEL_3_58 */
        Camel.FolderThread? thread = null;
        var worker = new Thread<void> ("thread-folder", () => {
#if HAS_CAMEL_3_58
            thread = new Camel.FolderThread (folder, (GLib.GenericArray<string>?) uids, Camel.FolderThreadFlags.NONE);
#else
            thread = new Camel.FolderThread (folder, uids, false);
#endif /* HAS_CAMEL_3_58 */
            Idle.add (build_thread.callback);
        });
        yield;
        worker.join ();
        return thread;
    }

    public async void refresh_folder (GLib.Cancellable? cancellable = null) {
        refresh_stack.set_visible_child_name ("spinner");
        refreshing++;

        // Over a copy: another folder can be opened while these are still being fetched
        foreach (var folder in open_folders ().values) {
            try {
                yield folder.refresh_info (GLib.Priority.DEFAULT, cancellable);
            } catch (Error e) {
                if (!(e is GLib.IOError.CANCELLED)) {
                    warning ("Error fetching messages for '%s' from '%s': %s",
                    folder.display_name,
                    folder.parent_store.display_name,
                    e.message);
                }
            }
        }

        if (--refreshing == 0) {
            refresh_stack.set_visible_child_name ("button");
        }
    }

    private void folder_changed (Camel.FolderChangeInfo change_info, string service_uid, GLib.Cancellable cancellable) {
        if (cancellable.is_cancelled ()) {
            return;
        }

        lock (conversations) {
            lock (threads) {
                var search_result_uids = get_search_result_uids (service_uid);
                if (search_result_uids == null) {
                    return;
                }

#if HAS_CAMEL_3_58
                threads[service_uid] = new Camel.FolderThread (folders[service_uid], (GLib.GenericArray<string>?) search_result_uids, Camel.FolderThreadFlags.NONE);
#else
                threads[service_uid] = new Camel.FolderThread (folders[service_uid], search_result_uids, false);
#endif /* HAS_CAMEL_3_58 */

                change_info.get_removed_uids ().foreach ((uid) => {
                    var item = conversations[uid];
                    if (item != null) {
                        conversations.unset (uid);
                        list_store.remove (item);
                    }
                });

#if HAS_CAMEL_3_58
                unowned Camel.FolderThreadNode? child = threads[service_uid].get_tree ();
#else
                unowned Camel.FolderThreadNode? child = threads[service_uid].tree;
#endif /* HAS_CAMEL_3_58 */
                while (child != null) {
                    if (cancellable.is_cancelled ()) {
                        return;
                    }

#if HAS_CAMEL_3_58
                    var item = conversations[((Camel.MessageInfo?) child.get_item ()).uid];
#else
                    var item = conversations[child.message.uid];
#endif /* HAS_CAMEL_3_58 */
                    if (item == null) {
                        add_conversation_item (folder_info_flags[service_uid], child, threads[service_uid], service_uid);
                    } else {
                        if (item.is_older_than (child)) {
#if HAS_CAMEL_3_58
                            conversations.unset (((Camel.MessageInfo?) child.get_item ()).uid);
#else
                            conversations.unset (child.message.uid);
#endif /* HAS_CAMEL_3_58 */
                            list_store.remove (item);
                            add_conversation_item (folder_info_flags[service_uid], child, threads[service_uid], service_uid);
                        };
                    }

#if HAS_CAMEL_3_58
                    child = child.get_next ();
#else
                    child = child.next;
#endif /* HAS_CAMEL_3_58 */
                }

                update_list ();
            }
        }
    }

#if HAS_CAMEL_3_58
    private GenericArray<weak string>? get_search_result_uids (string service_uid) {
#else
    private GenericArray<string>? get_search_result_uids (string service_uid) {
#endif /* HAS_CAMEL_3_58 */
        if (hide_read_switch.active || hide_unstarred_switch.active) {
            filter_button.add_css_class (Granite.CssClass.ACCENT);
        } else {
            filter_button.remove_css_class (Granite.CssClass.ACCENT);
        }

        lock (folders) {
            if (folders[service_uid] == null) {
                return null;
            }

            var has_current_search_query = search_entry.text.strip () != "";
            if (unfiltered || (!has_current_search_query && !hide_read_switch.active && !hide_unstarred_switch.active)) {
#if HAS_CAMEL_3_58
                return folders[service_uid].dup_uids ();
#else
                return folders[service_uid].get_uids ();
#endif /* HAS_CAMEL_3_58 */
            }

            string[] current_search_expressions = {};

            if (hide_read_switch.active) {
                current_search_expressions += """(not (system-flag "Seen"))""";
            }

            if (hide_unstarred_switch.active) {
                current_search_expressions += """(system-flag "Flagged")""";
            }

            if (has_current_search_query) {
                foreach (var expression in SearchQuery.parse (search_entry.text).to_expressions ()) {
                    current_search_expressions += expression;
                }
            }

            string search_query = "(match-all (and " + string.joinv ("", current_search_expressions) + "))";

            try {
#if HAS_CAMEL_3_58
                GenericArray<weak string>? uids = null;
                folders[service_uid].search_sync (search_query, out uids, cancellable);
                return uids;
#else
                return folders[service_uid].search_by_expression (search_query, cancellable);
#endif /* HAS_CAMEL_3_58 */
            } catch (Error e) {
                if (!(e is GLib.IOError.CANCELLED)) {
                    warning ("Error while searching: %s", e.message);
                }

#if HAS_CAMEL_3_58
                return folders[service_uid].dup_uids ();
#else
                return folders[service_uid].get_uids ();
#endif /* HAS_CAMEL_3_58 */
            }
        }
    }

    private void add_conversation_item (Camel.FolderInfoFlags folder_info_flags, Camel.FolderThreadNode child, Camel.FolderThread thread, string service_uid) {
        var item = new ConversationItemModel (folder_info_flags, child, thread, service_uid);
#if HAS_CAMEL_3_58
        conversations[((Camel.MessageInfo?) child.get_item ()).uid] = item;
#else
        conversations[child.message.uid] = item;
#endif /* HAS_CAMEL_3_58 */
        list_store.insert_sorted (item, ConversationItemModel.compare_func);
    }

    private static bool filter_function (GLib.Object obj) {
        if (obj is ConversationItemModel) {
            var conversation_item = (ConversationItemModel)obj;
            return !conversation_item.deleted && !conversation_item.hidden;
        } else {
            return false;
        }
    }

    public void mark_read_selected_messages () {
        foreach (var item in get_selected_items ()) {
#if HAS_CAMEL_3_58
            ((Camel.MessageInfo?) item.node.get_item ()).set_flags (Camel.MessageFlags.SEEN, ~0);
#else
            item.node.message.set_flags (Camel.MessageFlags.SEEN, ~0);
#endif /* HAS_CAMEL_3_58 */
        }
    }

    public void mark_star_selected_messages () {
        foreach (var item in get_selected_items ()) {
#if HAS_CAMEL_3_58
            ((Camel.MessageInfo?) item.node.get_item ()).set_flags (Camel.MessageFlags.FLAGGED, ~0);
#else
            item.node.message.set_flags (Camel.MessageFlags.FLAGGED, ~0);
#endif /* HAS_CAMEL_3_58 */
        }
    }

    public void mark_unread_selected_messages () {
        foreach (var item in get_selected_items ()) {
#if HAS_CAMEL_3_58
            ((Camel.MessageInfo?) item.node.get_item ()).set_flags (Camel.MessageFlags.SEEN, 0);
#else
            item.node.message.set_flags (Camel.MessageFlags.SEEN, 0);
#endif /* HAS_CAMEL_3_58 */
        }
    }

    public void mark_unstar_selected_messages () {
        foreach (var item in get_selected_items ()) {
#if HAS_CAMEL_3_58
            ((Camel.MessageInfo?) item.node.get_item ()).set_flags (Camel.MessageFlags.FLAGGED, 0);
#else
            item.node.message.set_flags (Camel.MessageFlags.FLAGGED, 0);
#endif /* HAS_CAMEL_3_58 */
        }
    }

    public async uint move_selected_messages (MoveOperation.MoveType move_type, Variant? dst_folder_full_name = null, out string error_message) {
        error_message = "";
        ConversationItemModel[] moved_conversation_items = {};
        var move_threads = new Gee.HashMap<string, Gee.ArrayList<unowned Camel.FolderThreadNode?>> ();

        var selected_items = get_selected_items ();
        if (selected_items.length == 0) {
            return 0;
        }
        int selected_index = list_store.get_index_of (selected_items[0]);

        foreach (var selected_item_model in selected_items) {
            selected_item_model.hidden = true;
            moved_conversation_items += selected_item_model;

            if (move_threads[selected_item_model.service_uid] == null) {
                move_threads[selected_item_model.service_uid] = new Gee.ArrayList<unowned Camel.FolderThreadNode?> ();
            }

            move_threads[selected_item_model.service_uid].add (selected_item_model.node);
        }

        update_list ();
        // The next conversation has moved up into the place of the one that left
        select_row_at_index (selected_index);

        uint moved = 0;
        foreach (var service_uid in move_threads.keys) {
            try {
                uint n_messages_moved;
                var move_operation = yield new MoveOperation (folders[service_uid], move_type, move_threads[service_uid], dst_folder_full_name, out n_messages_moved);
                move_operation.undone.connect (() => unhide_conversations (moved_conversation_items));

                moved += n_messages_moved;
            } catch (Error e) {
                warning ("Failed to prepare move operation: %s", e.message);
                error_message = e.message;
            }
        }

        if (error_message != "") {
            unhide_conversations (moved_conversation_items);
        }

        return moved;
    }

    private void unhide_conversations (ConversationItemModel[] moved_conversation_items) {
        foreach (var item in moved_conversation_items) {
            item.hidden = false;
        }

        update_list ();
    }
}
