/*
 * SPDX-License-Identifier: LGPL-3.0-or-later
 * SPDX-FileCopyrightText: 2017-2026 elementary, Inc. (https://elementary.io)
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.ConversationListItem : Gtk.Widget {
    public signal void select ();
    public signal void activated ();

    public ConversationItemModel? model { get; private set; }

    private Gtk.Image status_icon;
    private Gtk.Label date;
    private Gtk.Label messages;
    private Gtk.Label source;
    private Gtk.Label topic;
    private Gtk.Revealer message_count_revealer;
    private Gtk.Revealer flagged_icon_revealer;
    private Gtk.Revealer status_revealer;
    private Gtk.Grid grid;
    private Adw.Carousel carousel;
    private Menu menu_model;
    private Gtk.PopoverMenu? menu = null;
    private ulong changed_handler = 0;
    // Set by a sideways drag or scroll on this row. The carousel also changes pages by itself while it is being laid out.
    private bool swiped = false;

    construct {
        status_icon = new Gtk.Image.from_icon_name ("mail-unread-symbolic");

        status_revealer = new Gtk.Revealer () {
            child = status_icon
        };

        var flagged_icon = new Gtk.Image.from_icon_name ("starred-symbolic");
        flagged_icon_revealer = new Gtk.Revealer () {
            child = flagged_icon
        };

        source = new Gtk.Label (null) {
            hexpand = true,
            ellipsize = Pango.EllipsizeMode.END,
            use_markup = true,
            xalign = 0
        };
        source.add_css_class ("title-3");

        messages = new Gtk.Label (null) {
            halign = Gtk.Align.END
        };
        messages.add_css_class (Granite.STYLE_CLASS_BADGE);
        messages.add_css_class (Granite.STYLE_CLASS_FLAT);

        message_count_revealer = new Gtk.Revealer () {
            child = messages
        };

        topic = new Gtk.Label (null) {
            hexpand = true,
            ellipsize = Pango.EllipsizeMode.END,
            xalign = 0
        };

        date = new Gtk.Label (null) {
            halign = Gtk.Align.END
        };
        date.add_css_class (Granite.CssClass.DIM);

        grid = new Gtk.Grid () {
            margin_top = 12,
            margin_bottom = 12,
            margin_start = 12,
            margin_end = 12,
            column_spacing = 12,
            row_spacing = 6,
            hexpand = true
        };

        grid.attach (status_revealer, 0, 0);
        grid.attach (flagged_icon_revealer, 0, 1, 1, 1);
        grid.attach (source, 1, 0, 1, 1);
        grid.attach (date, 2, 0, 2, 1);
        grid.attach (topic, 1, 1, 2, 1);
        grid.attach (message_count_revealer, 3, 1);

        var archive_affordance = new SwipeAffordance (
            _("Archive"), "mail-archive-symbolic", END
        );
        archive_affordance.add_css_class ("archive");

        var trash_affordance = new SwipeAffordance (
            _("Trash"), "edit-delete-symbolic", START
        );
        trash_affordance.add_css_class ("trash");

        carousel = new Adw.Carousel () {
            allow_scroll_wheel = false
        };
        carousel.append (grid);
        carousel.prepend (archive_affordance);
        carousel.append (trash_affordance);
        carousel.scroll_to (grid, false);
        carousel.set_parent (this);
        carousel.page_changed.connect (on_page_changed);

        add_css_class ("conversation-list-item");

        var click_controller = new Gtk.GestureClick () {
            button = Gdk.BUTTON_PRIMARY
        };
        click_controller.released.connect ((n_press, x, y) => {
            if (contains (x, y)) {
                activated ();
            }
        });
        add_controller (click_controller);

        var secondary_controller = new Gtk.GestureClick () {
            button = Gdk.BUTTON_SECONDARY
        };
        secondary_controller.released.connect ((n_press, x, y) => {
            select ();
            popup_menu ((int) x, (int) y, Gtk.Align.START);
        });
        add_controller (secondary_controller);

        // Both only watch, in the capture phase, so the carousel still gets the events
        var drag_watcher = new Gtk.GestureDrag () {
            propagation_phase = CAPTURE
        };
        drag_watcher.drag_update.connect ((offset_x, offset_y) => {
            if (Math.fabs (offset_x) > 8 && Math.fabs (offset_x) > Math.fabs (offset_y)) {
                swiped = true;
            }
        });
        add_controller (drag_watcher);

        var scroll_watcher = new Gtk.EventControllerScroll (BOTH_AXES) {
            propagation_phase = CAPTURE
        };
        scroll_watcher.scroll.connect ((dx, dy) => {
            if (Math.fabs (dx) > Math.fabs (dy)) {
                swiped = true;
            }

            return false;
        });
        add_controller (scroll_watcher);
    }

    public override void measure (Gtk.Orientation orientation, int for_size, out int minimum, out int natural,
                                  out int minimum_baseline, out int natural_baseline) {
        carousel.measure (orientation, for_size, out minimum, out natural, out minimum_baseline, out natural_baseline);
    }

    public override void size_allocate (int width, int height, int baseline) {
        carousel.allocate (width, height, baseline, null);

        // Before its first allocation the carousel can't be moved, and it may be left on the first page
        if (!swiped && carousel.position != 1) {
            carousel.scroll_to (grid, false);
        }

        if (menu != null) {
            menu.present ();
        }
    }

    public override void dispose () {
        unbind_model ();

        if (menu != null) {
            menu.unparent ();
            menu = null;
        }

        if (carousel != null) {
            carousel.unparent ();
            carousel = null;
        }

        base.dispose ();
    }

    // For the Menu key, which opens the menu at the side of the row
    public void popup_menu_at_side () {
        popup_menu (get_width (), get_height () / 2, Gtk.Align.CENTER);
    }

    private void popup_menu (int x, int y, Gtk.Align alignment) {
        if (menu == null) {
            menu = new Gtk.PopoverMenu.from_model (null) {
                has_arrow = false,
                position = BOTTOM
            };
            menu.set_parent (this);
        }

        menu.menu_model = menu_model;
        menu.halign = alignment;
        menu.pointing_to = Gdk.Rectangle () { x = x, y = y, width = 1, height = 1 };
        menu.popup ();
    }

    private void on_page_changed (uint index) {
        // Never archive or trash anything the person did not swipe
        var by_hand = swiped;
        swiped = false;
        if (index == 1 || !by_hand || !get_mapped ()) {
            return;
        }

        select ();

        if (index == 2) {
            activate_action_variant (MainWindow.ACTION_PREFIX + MainWindow.ACTION_MOVE_TO_TRASH, null);
        } else if (index == 0) {
            activate_action_variant (MainWindow.ACTION_PREFIX + MainWindow.ACTION_ARCHIVE, null);
        }

        Idle.add (() => {
            if (carousel != null) {
                carousel.scroll_to (grid, false);
            }

            return Source.REMOVE;
        });
    }

    public void bind_model (ConversationItemModel item_model) {
        unbind_model ();
        model = item_model;
        changed_handler = item_model.changed.connect (update);
        // The row may have been used for another conversation
        swiped = false;
        carousel.scroll_to (grid, false);
        update ();
    }

    public void unbind_model () {
        if (model != null && changed_handler != 0) {
            model.disconnect (changed_handler);
        }

        changed_handler = 0;
        model = null;

        if (menu != null) {
            menu.popdown ();
        }
    }

    private void update () {
        date.label = model.formatted_date;
        topic.label = model.subject;

        var source_label_text = "";
        if (Camel.FolderInfoFlags.TYPE_SENT == (model.folder_info_flags & Camel.FOLDER_TYPE_MASK)) {
            source_label_text = model.to;
        } else {
            source_label_text = model.from;
        }
        source.label = GLib.Markup.escape_text (source_label_text);
        tooltip_markup = GLib.Markup.printf_escaped ("<b>%s</b>\n%s", source_label_text, model.subject);

        uint num_messages = model.num_messages;
        messages.label = num_messages > 1 ? "%u".printf (num_messages) : "";
        message_count_revealer.reveal_child = num_messages > 1;

        if (model.unread) {
            grid.add_css_class ("unread-message");

            status_icon.icon_name = "mail-unread-symbolic";
            status_icon.tooltip_text = _("Unread");
            status_icon.add_css_class (Granite.CssClass.ACCENT);

            status_revealer.reveal_child = true;

            source.add_css_class (Granite.CssClass.ACCENT);
        } else {
            grid.remove_css_class ("unread-message");
            status_icon.remove_css_class (Granite.CssClass.ACCENT);
            source.remove_css_class (Granite.CssClass.ACCENT);

            if (model.replied_all || model.replied) {
                status_icon.icon_name = "mail-replied-symbolic";
                status_icon.tooltip_text = _("Replied");
                status_revealer.reveal_child = true;
            } else if (model.forwarded) {
                status_icon.icon_name = "mail-forwarded-symbolic";
                status_icon.tooltip_text = _("Forwarded");
                status_revealer.reveal_child = true;
            } else {
                status_revealer.reveal_child = false;
            }
        }

        flagged_icon_revealer.reveal_child = model.flagged;

        menu_model = new Menu ();
        menu_model.append (_("Move To Trash"), MainWindow.ACTION_PREFIX + MainWindow.ACTION_MOVE_TO_TRASH);

        if (!model.unread) {
            menu_model.append (_("Mark As Unread"), MainWindow.ACTION_PREFIX + MainWindow.ACTION_MARK_UNREAD);
        } else {
            menu_model.append (_("Mark as Read"), MainWindow.ACTION_PREFIX + MainWindow.ACTION_MARK_READ);
        }

        if (!model.flagged) {
            menu_model.append (_("Star"), MainWindow.ACTION_PREFIX + MainWindow.ACTION_MARK_STAR);
        } else {
            menu_model.append (_("Unstar"), MainWindow.ACTION_PREFIX + MainWindow.ACTION_MARK_UNSTAR);
        }

        if (menu != null) {
            menu.menu_model = menu_model;
        }
    }

    private class SwipeAffordance : Gtk.Box {
        public Gtk.Align alignment { get; construct; }
        public string icon_name { get; construct; }
        public string label { get; construct; }

        class construct {
            set_css_name ("affordance");
        }

        public SwipeAffordance (string label, string icon_name, Gtk.Align alignment) {
            Object (
                alignment: alignment,
                icon_name: icon_name,
                label: label
            );
        }

        construct {
            var image = new Gtk.Image.from_icon_name (icon_name);

            var label = new Gtk.Label (label);
            label.add_css_class (Granite.CssClass.SMALL);

            var box = new Gtk.Box (VERTICAL, 3) {
                halign = alignment,
                hexpand = true,
                valign = CENTER,
                vexpand = false
            };
            box.append (image);
            box.append (label);

            append (box);

            if (alignment == Gtk.Align.START) {
                add_css_class ("start");
            } else if (alignment == Gtk.Align.END) {
                add_css_class ("end");
            }
        }
    }
}
