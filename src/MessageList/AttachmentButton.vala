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

public class AttachmentButton : Gtk.FlowBoxChild {
    public Camel.MimePart mime_part { get; construct; }
    public unowned GLib.Cancellable loading_cancellable { get; construct; }

    private const string ACTION_GROUP_PREFIX = "attachmentbutton";
    private const string ACTION_PREFIX = ACTION_GROUP_PREFIX + ".";
    private const string ACTION_OPEN = "open";
    private const string ACTION_SAVE_AS = "save-as";

    private Gtk.Image preview_image;
    private Gtk.Label name_label;
    private Gtk.Label size_label;
    private Gtk.PopoverMenu? menu;

    public AttachmentButton (Camel.MimePart mime_part, GLib.Cancellable loading_cancellable) {
        Object (mime_part: mime_part,
            loading_cancellable: loading_cancellable
        );
    }

    construct {
        margin_top = 6;
        margin_bottom = 6;
        margin_start = 6;
        margin_end = 6;

        // These handlers are methods, not lambdas: a lambda here would keep the button alive for ever
        var open_action = new SimpleAction (ACTION_OPEN, null);
        open_action.activate.connect (on_open);
        var save_as_action = new SimpleAction (ACTION_SAVE_AS, null);
        save_as_action.activate.connect (on_save_as);

        var actions = new SimpleActionGroup ();
        actions.add_action (open_action);
        actions.add_action (save_as_action);
        insert_action_group (ACTION_GROUP_PREFIX, actions);

        var context_menu_model = new Menu ();
        context_menu_model.append (_("Open"), ACTION_PREFIX + ACTION_OPEN);
        context_menu_model.append (_("Save As…"), ACTION_PREFIX + ACTION_SAVE_AS);

        menu = new Gtk.PopoverMenu.from_model (context_menu_model) {
            has_arrow = false,
            halign = START
        };
        menu.set_parent (this);

        var grid = new Gtk.Grid () {
            margin_top = 6,
            margin_bottom = 6,
            margin_start = 6,
            margin_end = 6,
            column_spacing = 6
        };

        var mime_type = mime_part.get_content_type ().simple ();
        var glib_type = GLib.ContentType.from_mime_type (mime_type);
        var content_icon = GLib.ContentType.get_icon (glib_type);

        preview_image = new Gtk.Image.from_gicon (content_icon) {
            pixel_size = 32,
            valign = Gtk.Align.CENTER
        };

        name_label = new Gtk.Label (mime_part.get_filename ()) {
            xalign = 0
        };

        size_label = new Gtk.Label (null) {
            xalign = 0
        };
        size_label.add_css_class (Granite.CssClass.DIM);

        new Thread<void*> (null, () => {
            string? size_text = null;
            try {
                var size = mime_part.calculate_decoded_size_sync (loading_cancellable);
                size_text = GLib.format_size (size);
            } catch (Error e) {
                critical (e.message);
            }

            Idle.add (() => {
                if (size_text != null) {
                    size_label.label = size_text;
                } else {
                    size_label.label = _("Unknown");
                    size_label.add_css_class (Granite.CssClass.ERROR);
                }

                return GLib.Source.REMOVE;
            });

            return null;
        });

        grid.attach (preview_image, 0, 0, 1, 2);
        grid.attach (name_label, 1, 0, 1, 1);
        grid.attach (size_label, 1, 1, 1, 1);

        child = grid;

        var gesture_click = new Gtk.GestureClick () {
            button = 0
        };
        gesture_click.pressed.connect (on_pressed);
        add_controller (gesture_click);
    }

    public override void size_allocate (int width, int height, int baseline) {
        base.size_allocate (width, height, baseline);
        menu.present ();
    }

    public override void dispose () {
        if (menu != null) {
            menu.unparent ();
            menu = null;
        }

        base.dispose ();
    }

    private void on_pressed (Gtk.GestureClick gesture, int n_press, double x, double y) {
        if (gesture.get_current_event ().triggers_context_menu ()) {
            menu.pointing_to = Gdk.Rectangle () { x = (int) x, y = (int) y, width = 1, height = 1 };
            menu.popup ();
        } else {
            activate ();
        }

        gesture.set_state (CLAIMED);
        gesture.reset ();
    }

    private void on_open () {
        activate ();
    }

    private void on_save_as () {
        var dialog = new Gtk.FileDialog () {
            accept_label = _("Save"),
            initial_name = mime_part.get_filename ()
        };

        dialog.save.begin (get_root () as Gtk.Window, null, (obj, res) => {
            try {
                write_to_file.begin (dialog.save.end (res));
            } catch (Error e) {
                if (!(e is Gtk.DialogError.DISMISSED)) {
                    warning ("Could not choose where to save: %s", e.message);
                }
            }
        });
    }

    private async void write_to_file (GLib.File file) {
        try {
            var iostream = yield file.create_readwrite_async (GLib.FileCreateFlags.REPLACE_DESTINATION, GLib.Priority.DEFAULT, null);
            yield mime_part.content.decode_to_output_stream (iostream.output_stream, GLib.Priority.DEFAULT, null);
        } catch (Error e) {
            critical (e.message);
        }
    }
}
