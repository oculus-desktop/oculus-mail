/*
 * SPDX-License-Identifier: LGPL-3.0-or-later
 * SPDX-FileCopyrightText: 2017-2026 elementary, Inc. (https://elementary.io)
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.FolderList : Gtk.Box {
    public signal void folder_selected (Gee.Map<Backend.Account, Camel.FolderInfo?> folder_info_per_account);

    public const string ACTION_GROUP_PREFIX = "folder-list";
    public const string ACTION_PREFIX = ACTION_GROUP_PREFIX + ".";
    public const string ACTION_EDIT_ALIASES = "edit-alises";
    public const string ACTION_REFRESH_FOLDER = "refresh-folder";
    public const string ACTION_RENAME_FOLDER = "rename-folder";

    public Gtk.HeaderBar header_bar { get; private set; }

    private Marble.SourceList source_list;
    public signal void ai_inbox_selected ();
    private bool highlighting = false;
    // A folder asked to be marked before it was listed here, as in a window just opened
    private string? wanted_account = null;
    private string? wanted_folder = null;
    private bool holding = false;
    private Mail.SessionItemModel session_source_item;
    private Gee.HashMap<string, AccountItemModel> account_items = new Gee.HashMap<string, AccountItemModel> ();
    private static GLib.Settings settings;

    static construct {
        settings = new GLib.Settings ("com.oculusdesktop.mail");
    }

    construct {
        var application_instance = (Gtk.Application) GLib.Application.get_default ();

        var compose_button = new Gtk.Button.from_icon_name ("mail-message-new") {
            action_name = MainWindow.ACTION_PREFIX + MainWindow.ACTION_COMPOSE_MESSAGE,
            halign = START
        };
        compose_button.add_css_class (Granite.STYLE_CLASS_LARGE_ICONS);
        compose_button.tooltip_markup = Granite.markup_accel_tooltip (
            application_instance.get_accels_for_action (compose_button.action_name),
            _("Compose new message")
        );

        header_bar = new Gtk.HeaderBar () {
            title_widget = new Gtk.Label ("")
        };
        Utils.follow_window_controls (header_bar, Gtk.PackType.START);
        header_bar.pack_end (compose_button);
        header_bar.add_css_class (Granite.STYLE_CLASS_FLAT);

        var session = Mail.Backend.Session.get_default ();

        session_source_item = new Mail.SessionItemModel (session);

        // Opening a folder's menu doesn't open the folder
        source_list = new Marble.SourceList () {
            select_on_secondary_click = false
        };
        // First in the sidebar. Hidden while AI is off.
        var ai_item = new Marble.SourceList.Item (_("AI Inbox")) {
            icon = new ThemedIcon ("ai-ask-symbolic"),
            flush = true
        };
        source_list.root.add (ai_item);
        source_list.root.add (session_source_item);

        var gate = Marble.AiGate.get_default ();
        gate.bind_property ("available", ai_item, "visible", BindingFlags.SYNC_CREATE);
        ulong restore_handler = 0;
        restore_handler = gate.notify["available"].connect (() => {
            string uid, name;
            settings.get ("selected-folder", "(ss)", out uid, out name);
            if (gate.available && uid == "AI" && source_list.selected == null && !holding) {
                source_list.selected = ai_item;
            }
        });
        destroy.connect (() => gate.disconnect (restore_handler));

        source_list.vexpand = true;

        var dialogs_section = new Menu ();
        dialogs_section.append (_("Edit Signatures…"), Application.ACTION_PREFIX + Application.ACTION_MANAGE_SIGNATURES);
        dialogs_section.append (_("Account Settings…"), Application.ACTION_PREFIX + Application.ACTION_ACCOUNT_SETTINGS);

        var menu_model = new Menu ();
        menu_model.append (_("Always Show Remote Images"), Application.ACTION_PREFIX + Application.ACTION_LOAD_IMAGES);
        menu_model.append_section (null, dialogs_section);

        var app_menu = new Gtk.MenuButton () {
            icon_name = "open-menu-symbolic",
            menu_model = menu_model,
            tooltip_text = _("Menu")
        };
        app_menu.popover.has_arrow = false;

        var action_bar = new Gtk.ActionBar ();
        action_bar.add_css_class (Granite.STYLE_CLASS_FLAT);
        action_bar.pack_end (app_menu);

        orientation = VERTICAL;
        width_request = 100;
        add_css_class (Granite.STYLE_CLASS_SIDEBAR);
        append (header_bar);
        append (source_list);
        append (action_bar);

        session.get_accounts ().foreach ((account) => {
            add_account (account);
            return true;
        });

        session.account_added.connect (add_account);

        source_list.item_selected.connect ((item) => {
            if (item == null || highlighting) {
                return;
            }

            holding = false;
            wanted_account = null;

            if (item == ai_item) {
                ai_inbox_selected ();
                settings.set ("selected-folder", "(ss)", "AI", "");
            } else if (item is FolderItemModel) {
                var folder_info_per_account = new Gee.HashMap<Mail.Backend.Account, Camel.FolderInfo?> ();
                folder_info_per_account.set (item.account, item.folder_info);
                folder_selected (folder_info_per_account.read_only_view);

                settings.set ("selected-folder", "(ss)", item.account.service.uid, item.folder_info.full_name);

            } else if (item is GroupedFolderItemModel) {
                folder_selected (item.get_folder_info_per_account ());

                settings.set ("selected-folder", "(ss)", "GROUPED", item.name);
            }
        });

        var edit_aliases_action = new SimpleAction (ACTION_EDIT_ALIASES, VariantType.STRING);
        edit_aliases_action.activate.connect ((param) => {
            new AliasDialog (param.get_string ()) {
                transient_for = (Gtk.Window) get_root ()
            }.present ();
        });

        var action_group = new SimpleActionGroup ();
        action_group.add_action (edit_aliases_action);

        var refresh_folder_action = new SimpleAction (ACTION_REFRESH_FOLDER, new VariantType ("(ss)"));
        refresh_folder_action.activate.connect ((param) => {
            var item = find_folder_item (param);
            if (item != null) {
                item.refresh.begin ();
            }
        });
        action_group.add_action (refresh_folder_action);

        var rename_folder_action = new SimpleAction (ACTION_RENAME_FOLDER, new VariantType ("(ss)"));
        rename_folder_action.activate.connect ((param) => {
            var item = find_folder_item (param);
            if (item != null) {
                // Once the menu has closed, so it does not take the focus back from the entry
                Idle.add (() => {
                    source_list.start_editing_item (item);
                    return Source.REMOVE;
                });
            }
        });
        action_group.add_action (rename_folder_action);

        insert_action_group (ACTION_GROUP_PREFIX, action_group);
    }

    // Marks a folder as the one shown, without opening it: whoever asks loads what is in it
    public void highlight (string account_uid, string full_name) {
        var account_item = account_items[account_uid];
        var item = account_item != null ? account_item.get_folder_item (full_name) : null;
        highlighting = true;
        source_list.selected = item;
        highlighting = false;
        wanted_account = item == null ? account_uid : null;
        wanted_folder = full_name;
    }

    // Until a folder is marked or picked, or restore_saved_folder () is called, the saved folder is not opened
    public void hold_saved_folder () {
        holding = true;
    }

    // For when what was to be shown instead is not there after all
    public void restore_saved_folder () {
        holding = false;
        wanted_account = null;
        foreach (var account_item in account_items.values) {
            restore (account_item);
        }
    }

    private void restore (AccountItemModel account_item) {
        // Not over a folder the person has picked since
        if (holding || source_list.selected != null) {
            return;
        }

        string selected_folder_uid, selected_folder_name;
        settings.get ("selected-folder", "(ss)", out selected_folder_uid, out selected_folder_name);

        if (account_item.account.service.uid == selected_folder_uid) {
            select_saved_folder (account_item, selected_folder_name);
        } else if (selected_folder_uid == "GROUPED") {
            select_saved_folder (session_source_item, selected_folder_name);
        }
    }

    private FolderItemModel? find_folder_item (Variant target) {
        string uid, full_name;
        target.get ("(ss)", out uid, out full_name);

        var account_item = account_items[uid];
        return account_item != null ? account_item.get_folder_item (full_name) : null;
    }

    private void add_account (Mail.Backend.Account account) {
        var account_item = new Mail.AccountItemModel (account);
        account_items[account.service.uid] = account_item;
        account_item.start_edit.connect ((item) => source_list.start_editing_item (item));
        source_list.root.add (account_item);
        // Once from what is saved, and again when the server has answered
        account_item.loaded.connect (() => {
            if (wanted_account == account.service.uid) {
                highlight (wanted_account, wanted_folder);
            }
            restore (account_item);
        });
        // In a later turn: in a window opened again the accounts are already there, and nothing is listening for a
        // selected folder until this list has been built
        Idle.add (() => {
            account_item.load ();
            return Source.REMOVE;
        });
    }

    private bool select_saved_folder (Marble.SourceList.ExpandableItem item, string selected_folder_name) {
        foreach (var child in item.children) {
            if (child is FolderItemModel) {
                if (select_saved_folder ((Marble.SourceList.ExpandableItem) child, selected_folder_name)) {
                    return true;
                }

                unowned FolderItemModel folder_item = (FolderItemModel) child;
                if (folder_item.folder_info.full_name == selected_folder_name) {
                    source_list.selected = child;

                    var folder_info_per_account = new Gee.HashMap<Mail.Backend.Account, Camel.FolderInfo?> ();
                    folder_info_per_account.set (folder_item.account, folder_item.folder_info);
                    folder_selected (folder_info_per_account.read_only_view);
                    return true;
                }
            } else if (child is GroupedFolderItemModel) {
                unowned GroupedFolderItemModel grouped_folder_item = (GroupedFolderItemModel) child;
                if (grouped_folder_item.name == selected_folder_name) {
                    source_list.selected = child;
                    folder_selected (grouped_folder_item.get_folder_info_per_account ());
                    return true;
                }
            }
        }

        return false;
    }
}
