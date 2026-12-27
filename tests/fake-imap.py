#!/usr/bin/python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Oculus Desktop Project
"""A small IMAP server on 127.0.0.1 for the tests: just enough of RFC 3501 for Camel's IMAPx provider.

usage: fake-imap.py PORT_FILE LOG_FILE

It listens on a free port and writes the number to PORT_FILE. Every command it receives goes to LOG_FILE, so a test
can check what the program asked the server to do."""

import os
import re
import socketserver
import sys
import threading
import time

lock = threading.RLock()


class Message:
    def __init__(self, uid, flags, source):
        self.uid = uid
        self.flags = set(flags)
        self.source = source


class Mailbox:
    def __init__(self, attribute=""):
        self.attribute = attribute
        self.messages = []
        self.next_uid = 1

    def add(self, source, flags=()):
        message = Message(self.next_uid, flags, source)
        self.next_uid += 1
        self.messages.append(message)
        return message


def message(subject, sender, to, day, body, extra=(), content_type="text/plain; charset=utf-8"):
    headers = [
        "From: " + sender,
        "To: " + to,
        "Subject: " + subject,
        "Date: %02d Dec 2026 10:00:00 +0000" % day,
        "Message-ID: <%s@test>" % re.sub(r"\W+", "-", subject.lower()),
        "MIME-Version: 1.0",
        "Content-Type: " + content_type,
    ]
    headers.extend(extra)
    return ("\r\n".join(headers) + "\r\n\r\n" + body.replace("\n", "\r\n")).encode()


def account_one():
    boxes = {name: Mailbox(attr) for name, attr in (
        ("INBOX", ""), ("Drafts", "\\Drafts"), ("Sent", "\\Sent"), ("Archive", "\\Archive"),
        ("Trash", "\\Trash"), ("Junk", "\\Junk"), ("Projects", ""), ("Projects/Old", ""))}
    inbox = boxes["INBOX"]
    me = "Test Person <me@example.com>"
    inbox.add(message("Lunch on Friday", "Anna Lee <anna@example.com>", me, 1,
                      "Are you free for lunch on Friday?\n"), ["\\Seen"])
    inbox.add(message("Re: Lunch on Friday", "Bob <bob@example.com>", me + ", Carol <carol@example.com>", 2,
                      "I can come too.\n",
                      ["In-Reply-To: <lunch-on-friday@test>", "References: <lunch-on-friday@test>",
                       "Cc: Dan <dan@example.com>"]))
    inbox.add(message("Quarterly report", "Reports <reports@example.com>", me, 3,
                      "--B\nContent-Type: text/plain\n\nThe report is attached.\n"
                      "--B\nContent-Type: text/csv; name=report.csv\n"
                      "Content-Disposition: attachment; filename=report.csv\n\na,b\n1,2\n--B--\n",
                      content_type="multipart/mixed; boundary=B"), ["\\Flagged"])
    inbox.add(message("Newsletter", "News <news@example.org>", me, 4,
                      "<html><body><p>Big <a href=\"https://example.org/x\">sale</a></p>"
                      "<img src=\"https://127.0.0.1:47613/pixel.png\"></body></html>\n",
                      content_type="text/html; charset=utf-8"), ["\\Seen"])
    boxes["Sent"].add(message("Holiday plans", me, "Anna Lee <anna@example.com>", 5, "See you there.\n"), ["\\Seen"])
    boxes["Drafts"].add(message("Unfinished", me, "Bob <bob@example.com>", 6,
                                "<html><body><div id=\"elementary-message-body\">half written</div></body></html>\n",
                                content_type="text/html; charset=utf-8"), ["\\Draft", "\\Seen"])
    boxes["Projects"].add(message("Roadmap", "Anna Lee <anna@example.com>", me, 7, "Next year.\n"), ["\\Seen"])
    return boxes


def account_two():
    boxes = {name: Mailbox(attr) for name, attr in (
        ("INBOX", ""), ("Sent", "\\Sent"), ("Archive", "\\Archive"), ("Trash", "\\Trash"), ("Drafts", "\\Drafts"))}
    boxes["INBOX"].add(message("Invoice 42", "Billing <billing@example.net>", "work@example.net", 8,
                               "Please pay.\n"))
    return boxes


accounts = {}


class Handler(socketserver.StreamRequestHandler):
    def send(self, line):
        self.wfile.write(line.encode() + b"\r\n" if isinstance(line, str) else line)
        self.wfile.flush()

    def read_command(self):
        """One command line, with any literals collected into a list."""
        literals = []
        line = self.rfile.readline()
        if not line:
            return None, literals
        text = line.decode("utf-8", "replace").rstrip("\r\n")
        while True:
            match = re.search(r"\{(\d+)(\+?)\}$", text)
            if not match:
                return text, literals
            if not match.group(2):
                self.send("+ go on")
            literals.append(self.rfile.read(int(match.group(1))))
            rest = self.rfile.readline().decode("utf-8", "replace").rstrip("\r\n")
            text = text[:match.start()] + "{}" + rest

    def handle(self):
        # The connection is already signed in, so no keyring or password prompt is ever involved
        self.boxes = accounts[self.server.account]
        self.selected = None
        self.known = 0
        self.send("* PREAUTH [CAPABILITY IMAP4rev1 UIDPLUS NAMESPACE] ready")
        while True:
            line, literals = self.read_command()
            if line is None:
                return
            with self.server.log_lock:
                self.server.log.write(line + "\n")
                self.server.log.flush()
            tag, _, rest = line.partition(" ")
            command, _, args = rest.partition(" ")
            command = command.upper()
            if command == "UID":
                command, _, args = args.partition(" ")
                command = "UID " + command.upper()
            handler = getattr(self, "do_" + command.replace(" ", "_").lower(), None)
            # A test writes a number of seconds into this file to make every reply that late
            try:
                with open(self.server.log.name + ".slow", encoding="utf-8") as slow:
                    time.sleep(float(slow.read()))
            except FileNotFoundError:
                pass
            # A test writes a number of seconds into this file to make every message body that late, and the log
            # then says how many were being asked for at once
            if command == "UID FETCH" and "BODY" in args.upper() and "HEADER" not in args.upper():
                self.server.hold_body()
            try:
                if command == "LOGOUT":
                    self.send("* BYE")
                    self.send(tag + " OK bye")
                    return
                if command == "IDLE":
                    self.send("+ idling")
                    self.rfile.readline()
                    self.send(tag + " OK idle done")
                elif handler:
                    with lock:
                        code = handler(args, literals)
                    self.send("%s %s" % (tag, code or "OK done"))
                else:
                    self.send(tag + " BAD unknown command")
            except (BrokenPipeError, ConnectionResetError):
                return

    def do_capability(self, args, literals):
        self.send("* CAPABILITY IMAP4rev1 UIDPLUS NAMESPACE")

    def do_namespace(self, args, literals):
        self.send('* NAMESPACE (("" "/")) NIL NIL')

    def do_noop(self, args, literals):
        self.report_new()

    def do_check(self, args, literals):
        self.report_new()

    def report_new(self):
        if self.selected is not None and len(self.selected.messages) > self.known:
            self.known = len(self.selected.messages)
            self.send("* %d EXISTS" % self.known)

    def name_of(self, args):
        match = re.match(r'\s*(?:"((?:[^"\\]|\\.)*)"|(\S+))\s*(.*)', args)
        return (match.group(1) if match.group(1) is not None else match.group(2)), match.group(3)

    def do_list(self, args, literals, command="LIST"):
        # A test makes this file to have the server refuse to list folders
        if os.path.exists(self.server.log.name + ".nolist"):
            return "NO folders are not available"
        _, rest = self.name_of(args)
        pattern, _ = self.name_of(rest)
        regex = "".join(".*" if c == "*" else "[^/]*" if c == "%" else re.escape(c) for c in pattern) + "$"
        for name, box in self.boxes.items():
            if re.match(regex, name, re.IGNORECASE if name == "INBOX" else 0):
                children = any(other.startswith(name + "/") for other in self.boxes)
                flags = ["\\HasChildren" if children else "\\HasNoChildren"]
                if box.attribute:
                    flags.append(box.attribute)
                self.send('* %s (%s) "/" "%s"' % (command, " ".join(flags), name))

    def do_lsub(self, args, literals):
        return self.do_list(args, literals, "LSUB")

    def do_status(self, args, literals):
        name, _ = self.name_of(args)
        box = self.boxes.get(name)
        if box is None:
            return "NO no such mailbox"
        unseen = sum(1 for m in box.messages if "\\Seen" not in m.flags)
        self.send('* STATUS "%s" (MESSAGES %d UNSEEN %d UIDVALIDITY 1 UIDNEXT %d)'
                  % (name, len(box.messages), unseen, box.next_uid))

    def do_select(self, args, literals, mode="READ-WRITE"):
        name, _ = self.name_of(args)
        box = self.boxes.get(name)
        if box is None:
            return "NO no such mailbox"
        self.selected = box
        self.known = len(box.messages)
        self.send("* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)")
        self.send("* %d EXISTS" % len(box.messages))
        self.send("* 0 RECENT")
        self.send("* OK [UIDVALIDITY 1] ok")
        self.send("* OK [UIDNEXT %d] ok" % box.next_uid)
        self.send("* OK [PERMANENTFLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft \\*)] ok")
        return "OK [%s] selected" % mode

    def do_examine(self, args, literals):
        return self.do_select(args, literals, "READ-ONLY")

    def do_close(self, args, literals):
        self.selected = None

    do_unselect = do_close

    def chosen(self, spec, by_uid=True):
        messages = self.selected.messages
        top = max([m.uid for m in messages], default=0) if by_uid else len(messages)
        wanted = []
        for part in spec.split(","):
            low, _, high = part.partition(":")
            low = top if low == "*" else int(low)
            high = low if not high else top if high == "*" else int(high)
            wanted.append((min(low, high), max(low, high)))
        for number, m in enumerate(messages, 1):
            key = m.uid if by_uid else number
            if any(low <= key <= high for low, high in wanted):
                yield number, m

    def fetch(self, args, by_uid):
        spec, _, items = args.partition(" ")
        items = items.upper()
        for number, m in list(self.chosen(spec, by_uid)):
            parts = ["UID %d" % m.uid]
            if "FLAGS" in items:
                parts.append("FLAGS (%s)" % " ".join(sorted(m.flags)))
            if "RFC822.SIZE" in items:
                parts.append("RFC822.SIZE %d" % len(m.source))
            out = "* %d FETCH (%s" % (number, " ".join(parts))
            data = out.encode()
            if "RFC822.HEADER" in items or "HEADER" in items:
                header = m.source.split(b"\r\n\r\n", 1)[0] + b"\r\n\r\n"
                label = "RFC822.HEADER" if "RFC822.HEADER" in items else "BODY[HEADER]"
                data += b" %s {%d}\r\n" % (label.encode(), len(header)) + header
            elif "BODY" in items:
                # A test makes a message the server will not hand over by putting these words in it
                if b"never downloads" in m.source:
                    continue
                partial = re.search(r"<(\d+)\.(\d+)>", items)
                body = m.source
                label = "BODY[]"
                if partial:
                    start, length = int(partial.group(1)), int(partial.group(2))
                    body = body[start:start + length]
                    label += "<%d>" % start
                data += b" %s {%d}\r\n" % (label.encode(), len(body)) + body
            self.send(data + b")\r\n")

    def do_fetch(self, args, literals):
        self.fetch(args, False)

    def do_uid_fetch(self, args, literals):
        self.fetch(args, True)

    def do_uid_search(self, args, literals):
        found = [m.uid for m in self.selected.messages]
        self.send("* SEARCH " + " ".join(map(str, found)))

    def do_uid_store(self, args, literals):
        spec, _, rest = args.partition(" ")
        operation, _, values = rest.partition(" ")
        flags = set(values.strip("()").split())
        for number, m in self.chosen(spec):
            if operation.startswith("+"):
                m.flags |= flags
            elif operation.startswith("-"):
                m.flags -= flags
            else:
                m.flags = set(flags)
            if "SILENT" not in operation.upper():
                self.send("* %d FETCH (UID %d FLAGS (%s))" % (number, m.uid, " ".join(sorted(m.flags))))

    def do_uid_copy(self, args, literals):
        spec, _, rest = args.partition(" ")
        name, _ = self.name_of(rest)
        target = self.boxes.get(name)
        if target is None:
            return "NO [TRYCREATE] no such mailbox"
        old, new = [], []
        for _, m in list(self.chosen(spec)):
            old.append(str(m.uid))
            new.append(str(target.add(m.source, m.flags).uid))
        return "OK [COPYUID 1 %s %s] copied" % (",".join(old), ",".join(new))

    def expunge(self, only=None):
        number = 1
        for m in list(self.selected.messages):
            if "\\Deleted" in m.flags and (only is None or m in only):
                self.selected.messages.remove(m)
                self.known -= 1
                self.send("* %d EXPUNGE" % number)
            else:
                number += 1

    def do_expunge(self, args, literals):
        self.expunge()

    def do_uid_expunge(self, args, literals):
        self.expunge([m for _, m in self.chosen(args.strip())])

    def do_append(self, args, literals):
        name, rest = self.name_of(args)
        box = self.boxes.get(name)
        if box is None:
            return "NO [TRYCREATE] no such mailbox"
        flags = re.search(r"\(([^)]*)\)", rest)
        added = box.add(literals[0], flags.group(1).split() if flags else ())
        return "OK [APPENDUID 1 %d] appended" % added.uid

    def do_create(self, args, literals):
        name, _ = self.name_of(args)
        if name in self.boxes:
            return "NO exists"
        self.boxes[name.rstrip("/")] = Mailbox()

    def do_delete(self, args, literals):
        name, _ = self.name_of(args)
        if self.boxes.pop(name, None) is None:
            return "NO no such mailbox"

    def do_rename(self, args, literals):
        old, rest = self.name_of(args)
        new, _ = self.name_of(rest)
        if old not in self.boxes or new in self.boxes:
            return "NO cannot rename"
        for name in list(self.boxes):
            if name == old or name.startswith(old + "/"):
                self.boxes[new + name[len(old):]] = self.boxes.pop(name)

    def do_subscribe(self, args, literals):
        pass

    do_unsubscribe = do_subscribe


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    waiting = 0

    def hold_body(self):
        try:
            with open(self.log.name + ".bodies", encoding="utf-8") as delay:
                seconds = float(delay.read())
        except FileNotFoundError:
            return
        with self.log_lock:
            self.waiting += 1
            self.log.write("# %d message bodies at once\n" % self.waiting)
            self.log.flush()
        time.sleep(seconds)
        with self.log_lock:
            self.waiting -= 1
    allow_reuse_address = True


def main():
    port_file, log_file = sys.argv[1], sys.argv[2]
    log = open(log_file, "a", encoding="utf-8")
    log_lock = threading.Lock()
    ports = []
    servers = []
    for name, make in (("one", account_one), ("two", account_two)):
        accounts[name] = make()
        server = Server(("127.0.0.1", 0), Handler)
        server.account, server.log, server.log_lock = name, log, log_lock
        servers.append(server)
        ports.append(server.server_address[1])
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    with open(port_file + ".part", "w", encoding="utf-8") as f:
        f.write(" ".join(map(str, ports)))
    import os
    os.rename(port_file + ".part", port_file)
    servers[0].serve_forever()


if __name__ == "__main__":
    main()
