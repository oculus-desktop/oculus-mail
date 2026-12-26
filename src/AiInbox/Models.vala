/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// What the AI Inbox works with. Nothing here touches Camel, the model or the screen.
namespace Mail.AiInbox {

    public const int64 WINDOW = 7 * 24 * 60 * 60;

    // One message a to-do or topic was made from, with enough kept to show and open it later
    public class MessageRef : Object {
        public string account_uid { get; set; default = ""; }
        public string folder { get; set; default = ""; }
        public string uid { get; set; default = ""; }
        // Camel's hash of the Message-ID, which stays the same when the message is moved. "" when it has none
        public string message_id { get; set; default = ""; }
        public string from { get; set; default = ""; }
        public string subject { get; set; default = ""; }
        public int64 date { get; set; default = 0; }
        // Set when its text could not be downloaded in this run
        public bool missing { get; set; default = false; }

        // Names the message however often it is read again
        public string key {
            owned get {
                return account_uid + "|" + (message_id != "" ? message_id : folder + "/" + uid);
            }
        }

        public Json.Object to_json () {
            var o = new Json.Object ();
            o.set_string_member ("account", account_uid);
            o.set_string_member ("folder", folder);
            o.set_string_member ("uid", uid);
            o.set_string_member ("id", message_id);
            o.set_string_member ("from", from);
            o.set_string_member ("subject", subject);
            o.set_int_member ("date", date);
            return o;
        }

        public static MessageRef from_json (Json.Object o) {
            var message = new MessageRef ();
            message.account_uid = o.get_string_member_with_default ("account", "");
            message.folder = o.get_string_member_with_default ("folder", "");
            message.uid = o.get_string_member_with_default ("uid", "");
            message.message_id = o.get_string_member_with_default ("id", "");
            message.from = o.get_string_member_with_default ("from", "");
            message.subject = o.get_string_member_with_default ("subject", "");
            message.date = o.get_int_member_with_default ("date", 0);
            return message;
        }

        public static string list_to_json (GenericArray<MessageRef> refs) {
            var array = new Json.Array ();
            foreach (var message in refs.data) {
                array.add_object_element (message.to_json ());
            }
            var node = new Json.Node (Json.NodeType.ARRAY);
            node.set_array (array);
            return Json.to_string (node, false);
        }

        public static GenericArray<MessageRef> list_from_json (string json) {
            var refs = new GenericArray<MessageRef> ();
            try {
                var node = Json.from_string (json);
                if (node != null && node.get_node_type () == Json.NodeType.ARRAY) {
                    foreach (var element in node.get_array ().get_elements ()) {
                        refs.add (from_json (element.get_object ()));
                    }
                }
            } catch (Error e) {
                warning ("AI Inbox: a saved message list could not be read: %s", e.message);
            }
            return refs;
        }

        public static int64 newest (GenericArray<MessageRef> refs) {
            int64 date = 0;
            foreach (var message in refs.data) {
                date = int64.max (date, message.date);
            }
            return date;
        }
    }

    public class Todo : Object {
        public string id { get; set; default = ""; }
        public string subject { get; set; default = ""; }
        public string summary { get; set; default = ""; }
        // The most relevant message first: the one "View" opens
        public GenericArray<MessageRef> refs { get; set; default = new GenericArray<MessageRef> (); }
        public bool reminded { get; set; default = false; }
        // 1 helpful, -1 not helpful, 0 not rated
        public int rating { get; set; default = 0; }
    }

    public class Topic : Object {
        public string icon { get; set; default = "other"; }
        public string subject { get; set; default = ""; }
        public string summary { get; set; default = ""; }
        // Newest first
        public GenericArray<MessageRef> refs { get; set; default = new GenericArray<MessageRef> (); }
    }

    // One conversation of an inbox, as far as the week goes
    public class Conversation : Object {
        // Oldest first
        public GenericArray<MessageRef> refs { get; set; default = new GenericArray<MessageRef> (); }
        public string account_name { get; set; default = ""; }
        public bool answered { get; set; default = false; }
        public bool flagged { get; set; default = false; }
    }

    // What the model noted about one conversation
    public class Note : Object {
        public string gist { get; set; default = ""; }
        public GenericArray<string> asks { get; set; default = new GenericArray<string> (); }
        public string deadline { get; set; default = ""; }
    }
}
