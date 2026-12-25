/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

/**
 * What is typed in the search entry. Plain words are searched for as they always were. Four words followed by a colon
 * narrow the search, and are checked here, so a question put in plain words can only ever become something this class
 * understands:
 *
 *     from:anna          the sender contains this (from:"Anna Lee" for several words)
 *     subject:invoice    the subject contains this
 *     after:2026-03-01   sent after the start of that day
 *     before:2026-05-31  sent before the end of that day
 */
public class Mail.SearchQuery : Object {
    public string text { get; private set; default = ""; }
    public string? sender { get; private set; default = null; }
    public string? subject { get; private set; default = null; }
    public DateTime? after { get; private set; default = null; }
    public DateTime? before { get; private set; default = null; }

    // Nothing is narrowed by an operator: the whole entry is the text, as it was before operators existed
    public bool has_operators {
        get {
            return sender != null || subject != null || after != null || before != null;
        }
    }

    public static SearchQuery parse (string raw) {
        var query = new SearchQuery ();
        var words = new GenericArray<string> ();

        foreach (var token in split (raw)) {
            var colon = token.index_of_char (':');
            var operator = colon > 0 ? token.substring (0, colon).down () : "";
            var value = colon > 0 ? unquote (token.substring (colon + 1)) : "";

            if (value != "" && operator == "from" && query.sender == null) {
                query.sender = value;
            } else if (value != "" && operator == "subject" && query.subject == null) {
                query.subject = value;
            } else if (operator == "after" && query.after == null && parse_day (value) != null) {
                query.after = parse_day (value);
            } else if (operator == "before" && query.before == null && parse_day (value) != null) {
                query.before = parse_day (value);
            } else {
                words.add (token);
            }
        }

        if (query.has_operators) {
            query.text = string.joinv (" ", words.data);
        } else {
            query.text = raw.strip ();
        }
        return query;
    }

    // The canonical spelling, which is what the search entry shows after a question has been turned into a search
    public string to_string () {
        string[] parts = {};
        if (text != "") {
            parts += text;
        }
        if (sender != null) {
            parts += "from:" + quote (sender);
        }
        if (subject != null) {
            parts += "subject:" + quote (subject);
        }
        if (after != null) {
            parts += "after:" + after.format ("%Y-%m-%d");
        }
        if (before != null) {
            parts += "before:" + before.format ("%Y-%m-%d");
        }
        return string.joinv (" ", parts);
    }

    // The Camel search expressions to put inside (and …). Every value goes through Camel.SExp.encode_string, so what was typed
    // (or came from a model) is only ever a string in the expression, never part of its structure.
    public string[] to_expressions () {
        string[] expressions = {};

        if (text != "") {
            expressions += """(or (header-contains "From" %s)(header-contains "Subject" %s)(body-contains %s))"""
                .printf (encode (text), encode (text), encode (text));
        }
        if (sender != null) {
            expressions += """(header-contains "From" %s)""".printf (encode (sender));
        }
        if (subject != null) {
            expressions += """(header-contains "Subject" %s)""".printf (encode (subject));
        }
        if (after != null) {
            // from the start of the next day on is after the whole of that day
            expressions += "(> (get-sent-date) %s)".printf (after.add_days (1).to_unix ().to_string ());
        }
        if (before != null) {
            expressions += "(< (get-sent-date) %s)".printf (before.add_days (1).to_unix ().to_string ());
        }
        return expressions;
    }

    private static string encode (string value) {
        var sb = new StringBuilder ();
        Camel.SExp.encode_string (sb, value);
        return sb.str;
    }

    // Local midnight at the start of the day, or null when it is not a date
    private static DateTime? parse_day (string value) {
        if (value.length != 10 || value[4] != '-' || value[7] != '-') {
            return null;
        }
        int year = 0, month = 0, day = 0;
        if (!int.try_parse (value.substring (0, 4), out year, null, 10)
            || !int.try_parse (value.substring (5, 2), out month, null, 10)
            || !int.try_parse (value.substring (8, 2), out day, null, 10)) {
            return null;
        }
        if (year < 1970 || year > 2200 || month < 1 || month > 12 || day < 1 || day > 31) {
            return null;
        }
        return new DateTime.local (year, month, day, 0, 0, 0);
    }

    // Words separated by spaces; a quote keeps what is inside it together
    private static string[] split (string raw) {
        string[] tokens = {};
        var current = new StringBuilder ();
        bool quoted = false;
        for (int i = 0; i < raw.length; i++) {
            var c = raw[i];
            if (c == '"') {
                quoted = !quoted;
                current.append_c (c);
            } else if (c.isspace () && !quoted) {
                if (current.len > 0) {
                    tokens += current.str;
                    current.truncate (0);
                }
            } else {
                current.append_c (c);
            }
        }
        if (current.len > 0) {
            tokens += current.str;
        }
        return tokens;
    }

    private static string unquote (string value) {
        if (value.length >= 2 && value.has_prefix ("\"") && value.has_suffix ("\"")) {
            return value.substring (1, value.length - 2).strip ();
        }
        return value.replace ("\"", "").strip ();
    }

    private static string quote (string value) {
        var clean = value.replace ("\"", "");
        return clean.contains (" ") ? "\"" + clean + "\"" : clean;
    }
}
