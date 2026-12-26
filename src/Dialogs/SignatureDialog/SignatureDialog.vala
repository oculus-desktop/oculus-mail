/*
* Copyright (c) 2017-2023 elementary, Inc. (https://elementary.io)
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
* along with this program. If not, see <http://www.gnu.org/licenses/>
*
* Authored by: Leonhard Kargl <leo.kargl@proton.me>
*/

public class Mail.SignatureDialog : Gtk.ApplicationWindow {
    private const string ACTION_GROUP_PREFIX = "win";
    private const string ACTION_PREFIX = ACTION_GROUP_PREFIX + ".";

    private ListStore signature_list;
    private Gtk.ListBox signature_list_box;
    private Gtk.Entry title_entry;
    private Mail.WebView web_view;
    private Signature? current_signature;
    private Signature? last_deleted_signature;
    private Granite.Toast toast;
    private Gtk.Button delete_button;
    private Gtk.MenuButton default_menubutton;
    private bool selection_change_ongoing = false;

    construct {
        // As with a header group: the start header has the start-side window buttons, the end header the others
        var start_header = new Gtk.HeaderBar () {
            show_title_buttons = false,
            title_widget = new Gtk.Label ("")
        };
        start_header.pack_start (new Gtk.WindowControls (START));
        start_header.add_css_class (Granite.STYLE_CLASS_FLAT);
        start_header.add_css_class (Granite.STYLE_CLASS_DEFAULT_DECORATION);
        start_header.add_css_class ("signature-header");

        var placeholder_title = new Gtk.Label (_("No Signatures")) {
            xalign = 0
        };

        var placeholder_description = new Gtk.Label (_("Add signatures using the button in the toolbar below")) {
            wrap = true,
            xalign = 0
        };
        placeholder_description.add_css_class (Granite.CssClass.DIM);
        placeholder_description.add_css_class (Granite.CssClass.SMALL);

        var placeholder = new Gtk.Box (VERTICAL, 0) {
            margin_start = 12,
            margin_end = 12
        };
        placeholder.append (placeholder_title);
        placeholder.append (placeholder_description);

        signature_list = new ListStore (typeof (Signature));

        signature_list_box = new Gtk.ListBox () {
            vexpand = true,
            selection_mode = BROWSE
        };
        signature_list_box.bind_model (signature_list, create_signature_row);
        signature_list_box.set_filter_func ((Gtk.ListBoxFilterFunc)filter_func);
        signature_list_box.set_placeholder (placeholder);
        signature_list_box.add_css_class ("signature-list");

        var add_box = new Gtk.Box (HORIZONTAL, 0);
        add_box.append (new Gtk.Image.from_icon_name ("list-add-symbolic"));
        add_box.append (new Gtk.Label (_("Create Signature")));

        var add_button = new Gtk.Button () {
            child = add_box,
            margin_top = 2,
            margin_bottom = 2
        };
        add_button.add_css_class ("image-button");

        var start_actionbar = new Gtk.ActionBar ();
        start_actionbar.add_css_class (Granite.STYLE_CLASS_FLAT);
        start_actionbar.pack_start (add_button);

        var start_box = new Gtk.Box (VERTICAL, 0);
        start_box.add_css_class (Granite.STYLE_CLASS_SIDEBAR);
        start_box.append (start_header);
        start_box.append (signature_list_box);
        start_box.append (start_actionbar);

        var title = new Granite.HeaderLabel (_("Title")) {
            margin_start = 9,
            valign = CENTER
        };

        var end_header = new Gtk.HeaderBar () {
            show_title_buttons = false,
            title_widget = new Gtk.Label ("")
        };
        end_header.pack_end (new Gtk.WindowControls (END));
        end_header.add_css_class (Granite.STYLE_CLASS_FLAT);
        end_header.add_css_class (Granite.STYLE_CLASS_DEFAULT_DECORATION);
        end_header.add_css_class ("signature-header");
        end_header.pack_start (title);

        title_entry = new Gtk.Entry () {
            margin_top = 2, //Work around a styling issue
            placeholder_text = _("For example “Work” or “Personal”"),
            sensitive = false
        };

        web_view = new Mail.WebView () {
            editable = true,
            sensitive = false
        };

        try {
            var template = resources_lookup_data ("/com/oculusdesktop/mail/blank-editor-template.html", ResourceLookupFlags.NONE);
            web_view.load_html ((string)template.get_data ());
        } catch (Error e) {
            warning ("Failed to load blank editor template: %s", e.message);
        }

        var frame = new Gtk.Frame (null) {
            margin_bottom = 12,
            child = web_view
        };

        delete_button = new Gtk.Button.from_icon_name ("edit-delete-symbolic") {
            halign = START,
            tooltip_text = _("Delete"),
            sensitive = false
        };
        delete_button.add_css_class (Granite.CssClass.ERROR);
        // A framed button, not a flat icon
        delete_button.remove_css_class ("image-button");
        delete_button.add_css_class ("text-button");

        var default_menu = new Menu ();

        var default_buttonbox = new Gtk.Box (HORIZONTAL, 0);
        default_buttonbox.append (new Gtk.Label (_("Set Default For…")));
        default_buttonbox.append (new Gtk.Image.from_icon_name ("pan-down-symbolic"));

        default_menubutton = new Gtk.MenuButton () {
            child = default_buttonbox,
            halign = END,
            hexpand = true,
            popover = new Gtk.PopoverMenu.from_model (default_menu) {
                has_arrow = false
            },
            direction = UP,
            sensitive = false
        };
        default_menubutton.get_first_child ().add_css_class ("text-button");

        var end_actionbar = new Gtk.Box (HORIZONTAL, 12) {
            margin_top = 12
        };
        end_actionbar.append (delete_button);
        end_actionbar.append (default_menubutton);

        var content_box = new Gtk.Box (VERTICAL, 0) {
            margin_start = 12,
            margin_end = 12,
            margin_bottom = 12
        };
        content_box.append (title_entry);
        content_box.append (new Granite.HeaderLabel (_("Signature")) { margin_top = 6 });
        content_box.append (frame);
        content_box.append (end_actionbar);

        var end_box = new Gtk.Box (VERTICAL, 0);
        end_box.add_css_class (Granite.STYLE_CLASS_VIEW);
        end_box.append (end_header);
        end_box.append (content_box);

        var paned = new Gtk.Paned (HORIZONTAL) {
            position = 140,
            start_child = start_box,
            resize_start_child = false,
            shrink_start_child = false,
            end_child = end_box,
            resize_end_child = true,
            shrink_end_child = false
        };

        toast = new Granite.Toast ("");
        toast.set_default_action (_("Undo"));

        var overlay = new Gtk.Overlay () {
            child = paned
        };
        overlay.add_overlay (toast);

        // Both headers are the same height, so the panes line up
        var header_size_group = new Gtk.SizeGroup (VERTICAL);
        header_size_group.add_widget (start_header);
        header_size_group.add_widget (end_header);

        default_height = 300;
        default_width = 500;
        // Each pane has its own header bar, so the window itself draws none
        titlebar = new Gtk.Grid () {
            visible = false
        };
        child = overlay;

        load_signatures.begin ();

        populate_default_menu (default_menu);

        action_state_changed.connect (update_default_signature);

        add_button.clicked.connect (() => create_new_signature.begin ());

        title_entry.changed.connect (() => {
            if (!selection_change_ongoing && signature_list_box.get_selected_row () != null) {
                ((Signature)signature_list_box.get_selected_row ()).title = title_entry.text;
            }
        });

        delete_button.clicked.connect (delete_selected_signature);

        toast.default_action.connect (() => {
            last_deleted_signature.undo_delete ();
            signature_list_box.invalidate_filter ();
        });

        // Methods, not lambdas using locals, so the window is freed when it closes
        signature_list_box.row_selected.connect (on_row_selected);

        close_request.connect (() => {
            finish.begin (() => {
                destroy ();
            });
            return Gdk.EVENT_STOP;
        });
    }

    private void on_row_selected (Gtk.ListBoxRow? row) {
        title_entry.sensitive = row != null;
        web_view.sensitive = row != null;
        delete_button.sensitive = row != null;
        default_menubutton.sensitive = row != null;

        set_selected_signature.begin ((Signature?) row);
    }

    private void add_signature (Signature signature) {
        signature.deleted.connect (on_signature_deleted);
        signature_list.append (signature);
    }

    private void on_signature_deleted (Signature signature) {
        uint position;
        if (signature_list.find (signature, out position)) {
            signature_list.remove (position);
        }
    }

    // Static, so the list doesn't hold on to the window
    private static Gtk.Widget create_signature_row (Object item) {
        return (Signature) item;
    }

    private static bool filter_func (Signature signature) {
        return !signature.is_deleted;
    }

    private async void finish () {
        /* Save the current open signature */
        yield set_selected_signature (null);

        // Backwards, as deleted signatures leave the list
        for (int i = (int) signature_list.n_items - 1; i >= 0; i--) {
            var signature = (Signature) signature_list.get_item (i);
            if (signature.is_deleted) {
                yield signature.finish_delete_signature ();
            }
        }
    }

    private async void set_selected_signature (Signature? signature) {
        if (current_signature != null) {
            // Nothing comes back when the page cannot be asked: what was there is kept
            var body = yield web_view.get_body_html ();
            if (body != null) {
                current_signature.content = body;
            }
            yield current_signature.save ();
        }

        current_signature = signature;

        if (signature == null) {
            title_entry.text = "";
            web_view.set_content_of_element ("body", "");

            return;
        }

        selection_change_ongoing = true;

        title_entry.text = signature.title;
        web_view.set_content_of_element ("body", signature.content);

        unowned var session = Backend.Session.get_default ();
        foreach (var account in session.get_accounts ()) {
            var identity_source = session.get_identity_source_for_account_uid (account.service.uid);
            unowned var identity_extension = (E.SourceMailIdentity)identity_source.get_extension (E.SOURCE_EXTENSION_MAIL_IDENTITY);
            if (identity_extension.signature_uid == signature.uid) {
                change_action_state (account.service.uid, true);
            } else {
                change_action_state (account.service.uid, false);
            }
        }

        selection_change_ongoing = false;
    }

    private async void load_signatures () {
        foreach (var signature_source in Mail.Backend.Session.get_default ().get_all_signature_sources ()) {
            var signature = yield new Signature (signature_source);
            add_signature (signature);
        }

        signature_list_box.select_row (signature_list_box.get_row_at_index (0));
    }

    private void populate_default_menu (Menu menu) {
        unowned var session = Backend.Session.get_default ();
        foreach (var account in session.get_accounts ()) {
            var action = new SimpleAction.stateful (account.service.uid, null, false);
            add_action (action);
            menu.append (account.service.display_name, ACTION_PREFIX + account.service.uid);
        }
    }

    private void update_default_signature (string account_uid, Variant? set_default) {
        if (selection_change_ongoing || current_signature == null) {
            return;
        }

        unowned var session = Backend.Session.get_default ();
        if (set_default.get_boolean ()) {
            session.set_signature_uid_for_account_uid.begin (account_uid, current_signature.uid);
        } else {
            session.set_signature_uid_for_account_uid.begin (account_uid, "none");
        }
    }

    private async void create_new_signature () {
        var new_signature_source = yield Mail.Backend.Session.get_default ().create_new_signature ();

        if (new_signature_source == null) {
            return;
        }

        var new_signature = yield new Signature (new_signature_source);
        add_signature (new_signature);
        signature_list_box.select_row (new_signature);
    }

    private void delete_selected_signature () {
        var signature = (Signature)signature_list_box.get_selected_row ();
        var index = signature.get_index () + 1;
        last_deleted_signature = signature;

        signature.delete_signature ();

        signature_list_box.invalidate_filter ();
        signature_list_box.select_row (signature_list_box.get_row_at_index (index));

        toast.title = _("'%s' deleted").printf (signature.title);
        toast.send_notification ();
    }
}
