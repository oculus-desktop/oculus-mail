/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

void main (string[] args) {
    Test.init (ref args);

    Test.add_func ("/reply-headers/first-reply", () => {
        assert (Mail.ReplyHeaders.references (null, null, "a@example.com") == "<a@example.com>");
    });

    Test.add_func ("/reply-headers/adds-to-the-parents", () => {
        var references = Mail.ReplyHeaders.references ("<a@x>\r\n <b@x>", "<b@x>", "c@x");
        assert (references == "<a@x> <b@x> <c@x>");
    });

    Test.add_func ("/reply-headers/in-reply-to-stands-in", () => {
        assert (Mail.ReplyHeaders.references (null, "<a@x>", "<b@x>") == "<a@x> <b@x>");
        // Two IDs there do not say which came first
        assert (Mail.ReplyHeaders.references (null, "<a@x> <z@x>", "b@x") == "<b@x>");
    });

    Test.add_func ("/reply-headers/nothing-known", () => {
        assert (Mail.ReplyHeaders.references (null, null, null) == null);
        assert (Mail.ReplyHeaders.references ("garbage", null, "") == null);
    });

    Test.add_func ("/reply-headers/no-injection", () => {
        assert (Mail.ReplyHeaders.bracketed ("a@x\r\nBcc: someone@evil.example") == null);
    });

    Test.run ();
}
