/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// The headers that tell other mail apps what a reply answers, so they can show it in the same thread
namespace Mail.ReplyHeaders {
    // RFC 5322 3.6.4: the parent's References (or else its In-Reply-To, if that names one message) and then its own ID.
    // Camel gives the ID without its angle brackets. Null if nothing is known about the parent.
    public static string? references (string? parent_references, string? parent_in_reply_to, string? parent_id) {
        var ids = message_ids (parent_references);
        if (ids.length == 0) {
            var in_reply_to = message_ids (parent_in_reply_to);
            if (in_reply_to.length == 1) {
                ids = in_reply_to;
            }
        }

        var id = bracketed (parent_id);
        if (id != null) {
            ids += id;
        }

        return ids.length > 0 ? string.joinv (" ", ids) : null;
    }

    public static string? bracketed (string? message_id) {
        if (message_id == null) {
            return null;
        }

        var id = message_id.strip ();
        if (id.has_prefix ("<")) {
            id = id.substring (1);
        }

        if (id.has_suffix (">")) {
            id = id.substring (0, id.length - 1);
        }

        // Anything else would not survive as one ID, and a line break would start a header of its own
        if (id == "" || id.index_of_char (' ') >= 0 || id.index_of_char ('\n') >= 0 || id.index_of_char ('\r') >= 0
            || id.index_of_char ('<') >= 0 || id.index_of_char ('>') >= 0) {
            return null;
        }

        return "<%s>".printf (id);
    }

    // The <...> IDs in a header, which may be folded over several lines
    private static string[] message_ids (string? header) {
        string[] ids = {};
        if (header == null) {
            return ids;
        }

        try {
            MatchInfo match;
            var found = new Regex ("<[^<>\\s]+>").match (header, 0, out match);
            while (found) {
                ids += match.fetch (0);
                found = match.next ();
            }
        } catch (RegexError e) {
            warning ("Unable to read message IDs: %s", e.message);
        }

        return ids;
    }
}
