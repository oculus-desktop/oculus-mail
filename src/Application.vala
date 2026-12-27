/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2017-2023 elementary, Inc. (https://elementary.io)
 */

public class Mail.Application : Gtk.Application {
    const OptionEntry[] OPTIONS = {
        { "background", 'b', 0, OptionArg.NONE, out run_in_background, "Run the Application in background", null},
        { null }
    };

    public const string ACTION_GROUP_PREFIX = "app";
    public const string ACTION_PREFIX = ACTION_GROUP_PREFIX + ".";

    public const string ACTION_ACCOUNT_SETTINGS = "account-settings";
    public const string ACTION_LOAD_IMAGES = "always-load-remote-images";
    public const string ACTION_MANAGE_SIGNATURES = "manage-signatures";
    public const string ACTION_OPEN_MESSAGES = "open-messages";

    private const string THEME_NAMESPACE = "io.elementary.settings-daemon.interface";

    public static GLib.Settings settings;
    public static bool run_in_background;
    private Gtk.Settings gtk_settings;
    private bool first_activation = true;
    // Granite knows which theme is chosen, but keeps it to itself
    private DBusProxy? portal_settings;
    private string theme = "watson";
    private Gtk.CssProvider glass_provider;
    private Gtk.CssProvider solid_provider;

    public Application () {
        Object (
            application_id: "com.oculusdesktop.mail",
            flags: ApplicationFlags.HANDLES_COMMAND_LINE
        );
    }

    static construct {
        settings = new GLib.Settings ("com.oculusdesktop.mail");
        SettingsMigration.migrate_app (new GLib.Settings ("io.elementary.mail"), settings);
    }

    construct {
        Intl.setlocale (LocaleCategory.ALL, "");
        Intl.bindtextdomain (GETTEXT_PACKAGE, LOCALEDIR);
        Intl.bind_textdomain_codeset (GETTEXT_PACKAGE, "UTF-8");
        Intl.textdomain (GETTEXT_PACKAGE);

        add_main_option_entries (OPTIONS);
    }

    public override int command_line (ApplicationCommandLine command_line) {
        activate ();

        string[] argv = command_line.get_arguments ();

        var main_window = find_main_window ();

        // The only arguments we support are mailto: URLs passed in by the OS. See RFC 2368 for
        // details. We handle the most commonly used fields.
        foreach (var mailto_uri in argv[1:argv.length]) {
            string to = null;

            try {
                GLib.Uri? mailto= null;
                try {
                    mailto = GLib.Uri.parse (mailto_uri, GLib.UriFlags.NONE);
                } catch (Error e) {
                    throw new OptionError.BAD_VALUE ("Argument is not a URL.");
                }

                if (mailto == null) {
                    throw new OptionError.BAD_VALUE ("Argument is not a URL.");
                }

                if (mailto.get_scheme () != "mailto") {
                    throw new OptionError.BAD_VALUE ("Cannot open non-mailto: URL");
                }

                to = GLib.Uri.unescape_string (mailto.get_path ());

                if (main_window.is_session_started) {
                    new Composer (to, mailto.get_query ()).present ();
                } else {
                    main_window.session_started.connect (() => {
                        new Composer (to, mailto.get_query ()).present ();
                    });
                }
            } catch (OptionError e) {
                warning ("Argument parsing error. %s", e.message);
            }
        }

        return 0;
    }

    protected override void startup () {
        base.startup ();

        Granite.init ();

        // With no font DPI, as on a bare compositor, WebKit zooms every web view after the first by the screen's
        // physical DPI, which can leave messages blank
        if (Gtk.Settings.get_default ().gtk_xft_dpi <= 0) {
            Gtk.Settings.get_default ().gtk_xft_dpi = 96 * 1024;
        }

        gtk_settings = Gtk.Settings.get_default ();
        gtk_settings.gtk_icon_theme_name = "elementary";

        // Granite.init swaps the elementary stylesheet for an empty one, but Mail is styled by both
        glass_provider = new Gtk.CssProvider ();
        glass_provider.load_from_resource ("/com/oculusdesktop/mail/Glass.css");
        solid_provider = new Gtk.CssProvider ();
        solid_provider.load_from_resource ("/com/oculusdesktop/mail/Solid.css");
        follow_theme ();
        update_stylesheet ();
        Granite.Settings.get_default ().notify["accent-color"].connect (update_stylesheet);

        var css_provider = new Gtk.CssProvider ();
        css_provider.load_from_resource ("/com/oculusdesktop/mail/Application.css");
        Gtk.StyleContext.add_provider_for_display (Gdk.Display.get_default (), css_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);

        var quit_action = new SimpleAction ("quit", null);
        quit_action.activate.connect (() => {
            foreach (unowned var window in get_windows ()) {
                if (window is MainWindow) {
                    ((MainWindow) window).save_window_state ();
                    window.destroy ();
                    break;
                }
            }
        });
        add_action (quit_action);
        set_accels_for_action ("app.quit", {"<Control>q"});

        var manage_signatures_action = new SimpleAction (ACTION_MANAGE_SIGNATURES, null);
        manage_signatures_action.activate.connect (() => {
            new SignatureDialog () {
                transient_for = active_window
            }.present ();
        });

        var account_settings_action = new SimpleAction (ACTION_ACCOUNT_SETTINGS, null);
        account_settings_action.activate.connect (() => {
            open_online_accounts.begin (active_window);
        });

        var load_images_action = settings.create_action (ACTION_LOAD_IMAGES);

        // What clicking a new-mail notification does
        var open_messages_action = new SimpleAction (ACTION_OPEN_MESSAGES, new VariantType ("a(ssss)"));
        open_messages_action.activate.connect ((target) => {
            var messages = new GenericArray<AiInbox.MessageRef> ();
            var iter = target.iterator ();
            string account_uid, folder, uid, message_id;
            while (iter.next ("(ssss)", out account_uid, out folder, out uid, out message_id)) {
                messages.add (new AiInbox.MessageRef () {
                    account_uid = account_uid,
                    folder = folder,
                    uid = uid,
                    message_id = message_id
                });
            }
            activate ();
            find_main_window ().open_messages (messages);
        });

        add_action (open_messages_action);
        add_action (account_settings_action);
        add_action (load_images_action);
        add_action (manage_signatures_action);

        new InboxMonitor ().start.begin ();
        AiInbox.Service.get_default ().start ();
    }

    public override void activate () {
        if (first_activation) {
            first_activation = false;
            hold ();
        }

        if (run_in_background) {
            request_background.begin ();
            run_in_background = false;
            return;
        }

        var main_window = find_main_window ();
        if (main_window == null) {
            main_window = new MainWindow (this);
            add_window (main_window);

            int width, height;
            settings.get ("window-size", "(ii)", out width, out height);
            main_window.set_default_size (width, height);

            if (settings.get_boolean ("window-maximized")) {
                main_window.maximize ();
            }
        }

        main_window.present ();
    }

    private MainWindow? find_main_window () {
        foreach (unowned var window in get_windows ()) {
            if (window is MainWindow) {
                return (MainWindow) window;
            }
        }
        return null;
    }

    public static async void open_online_accounts (Gtk.Window? parent) {
        try {
            yield new Gtk.UriLauncher ("settings://accounts/online").launch (parent, null);
        } catch (Error e) {
            var dialog = new Granite.MessageDialog (
                _("Unable to open System Settings"),
                _("Open System Settings manually or install Evolution to set up online accounts."),
                new ThemedIcon ("preferences-system")
            ) {
                badge_icon = new ThemedIcon ("dialog-warning"),
                modal = true,
                transient_for = parent
            };
            dialog.response.connect (dialog.destroy);
            dialog.present ();
        }
    }

    public async void request_background () {
        var portal = new Xdp.Portal ();

        Xdp.Parent? parent = active_window != null ? Xdp.parent_new_gtk (active_window) : null;

        var command = new GenericArray<weak string> ();
        command.add ("com.oculusdesktop.mail");
        command.add ("--background");

        try {
            if (!yield portal.request_background (
                parent,
                _("Mail will automatically start when this device turns on and run when its window is closed so that it can send notifications when new mail arrives."),
                (owned) command,
                Xdp.BackgroundFlags.AUTOSTART,
                null
            )) {
                release ();
            }
        } catch (Error e) {
            if (e is IOError.CANCELLED) {
                debug ("Request for autostart and background permissions denied: %s", e.message);
                release ();
            } else {
                warning ("Failed to request autostart and background permissions: %s", e.message);
            }
        }
    }
    // The theme, now and when the person changes it. With no portal to ask, it is Watson.
    private void follow_theme () {
        try {
            portal_settings = new DBusProxy.for_bus_sync (
                BusType.SESSION, DBusProxyFlags.DO_NOT_LOAD_PROPERTIES, null,
                "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings"
            );
            portal_settings.g_signal.connect ((sender, signal_name, parameters) => {
                if (signal_name == "SettingChanged"
                    && parameters.get_child_value (0).get_string () == THEME_NAMESPACE
                    && parameters.get_child_value (1).get_string () == "theme") {
                    theme = theme_name (parameters.get_child_value (2).get_variant ());
                    update_stylesheet ();
                }
            });
            var reply = portal_settings.call_sync (
                "ReadOne", new Variant ("(ss)", THEME_NAMESPACE, "theme"), DBusCallFlags.NONE, -1
            );
            theme = theme_name (reply.get_child_value (0).get_variant ());
        } catch (Error e) {
            debug ("No theme from the portal: %s", e.message);
        }
    }

    private static string theme_name (Variant value) {
        return value.is_of_type (VariantType.STRING) ? value.get_string () : "watson";
    }

    private void update_stylesheet () {
        gtk_settings.gtk_theme_name = stylesheet_for (Granite.Settings.get_default ().accent_color, theme);

        // Mail's own additions for the look: one set for glass, one for the solid themes
        var display = Gdk.Display.get_default ();
        var glass = theme == "stained-glass";
        Gtk.StyleContext.remove_provider_for_display (display, glass ? solid_provider : glass_provider);
        Gtk.StyleContext.add_provider_for_display (
            display, glass ? glass_provider : solid_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1
        );
    }

    // The elementary stylesheet whose accent is nearest to the person's
    public static string stylesheet_for (Gdk.RGBA? accent, string theme = "watson") {
        const string[] NAMES = { "blueberry", "strawberry", "orange", "banana", "lime", "mint",
                                 "grape", "bubblegum", "cocoa", "slate", "latte" };
        const uint32[] COLORS = { 0x3689e6, 0xed5353, 0xffa154, 0xf9c440, 0x68b723, 0x28bca3,
                                  0xa56de2, 0xde3e80, 0x8a715e, 0x667885, 0xe7c591 };
        int best = 0;
        double best_distance = double.MAX;

        for (int i = 0; accent != null && i < NAMES.length; i++) {
            double red = accent.red * 255 - ((COLORS[i] >> 16) & 0xff);
            double green = accent.green * 255 - ((COLORS[i] >> 8) & 0xff);
            double blue = accent.blue * 255 - (COLORS[i] & 0xff);
            double distance = red * red + green * green + blue * blue;

            if (distance < best_distance) {
                best_distance = distance;
                best = i;
            }
        }

        // Each theme but Watson has its own stylesheet for every accent
        var suffix = theme == "stained-glass" ? "-glass" : theme == "tokyo" ? "-tokyo" : "";
        return "io.elementary.stylesheet." + NAMES[best] + suffix;
    }
}

public static int main (string[] args) {
    GLib.Environment.set_variable ("WEBKIT_DISABLE_COMPOSITING_MODE", "1", true);
    var application = new Mail.Application ();
    return application.run (args);
}
