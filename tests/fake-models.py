#!/usr/bin/python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Oculus Desktop Project
"""Stands in for the model service on its Unix socket, with fixed answers.

usage: fake-models.py SOCKET LOG_FILE

While SOCKET.none exists no model is installed. Requests go to LOG_FILE.

Requests for an answer of a given shape are the AI Inbox's: they are answered from what they say, so it does not matter
which other messages the test server holds that week."""

import json
import os
import re
import socketserver
import sys
from http.server import BaseHTTPRequestHandler

SOCKET, LOG = sys.argv[1], sys.argv[2]


# What the stand-in makes of a message or a note that names one of these
TASKS = (("water bill", "Pay the water bill", "money"), ("budget draft", "Review the budget draft", "work"))


def inbox_answer(system, user):
    if "take short notes" in system:
        notes = {}
        for n, block in re.findall(r"<<<MESSAGE (\d+)\n(.*?)\nMESSAGE>>>", user, re.S):
            subject = re.search(r"^Subject: (.*)$", block, re.M).group(1)
            asks = [task for words, task, _ in TASKS if words in block.lower()]
            notes.setdefault(int(n), {"n": int(n), "gist": subject, "asks": asks, "deadline": ""})
        return {"conversations": list(notes.values())}

    if "sort a person's recent email" in system:
        return {"open": [int(n) for n, line in re.findall(r"^(\d+)\. (.*)$", user, re.M)
                         if "newsletter" not in line.lower()]}

    lines = re.findall(r"^(\d+)\. (.*)$", user.split("Notes:\n", 1)[1], re.M)
    handled = re.findall(r"^H(\d+)\. (.*)$", user, re.M)
    found = []
    for words, task, icon in TASKS:
        numbers = [int(n) for n, line in lines if words in line.lower()]
        if not numbers:
            continue
        repeats = next((int(n) for n, line in handled if words in line.lower()), 0)
        found.append({"subject": task, "summary": "About the " + words + ".", "notes": numbers, "repeats": repeats,
                      "icon": icon})
    return {"todos": found} if "to-do list" in system else {"topics": found}


class Handler(BaseHTTPRequestHandler):
    def address_string(self):
        return "test"

    def log_message(self, *args):
        pass

    def reply(self, body, content_type="application/json"):
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        none = os.path.exists(SOCKET + ".none")
        if self.path == "/oculus/v1/status":
            self.reply(json.dumps({"enabled": True}))
        elif self.path == "/v1/models":
            self.reply(json.dumps({"data": [] if none else [{"id": "test"}]}))
        elif self.path == "/oculus/v1/catalog":
            self.reply(json.dumps({"models": [{"id": "test", "name": "Test", "kind": "chat", "tools": False}]}))
        else:
            self.send_error(404)

    def do_POST(self):
        request = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        with open(LOG, "a", encoding="utf-8") as log:
            log.write(request + "\n")
        body = json.loads(request)
        if "response_format" in body:
            content = json.dumps(inbox_answer(body["messages"][0]["content"], body["messages"][-1]["content"]))
            self.reply(json.dumps({"choices": [{"message": {"content": content}, "finish_reason": "stop"}]}))
            return
        if "waiting for an answer" in request:
            answer = "1: YES: are you free on Friday\n2: NO\n3: NO\n4: NO\n5: NO"
        elif "Question:" in request and "Today is" in request:
            answer = "from:anna"
        else:
            answer = "A short answer."
        chunk = {"choices": [{"delta": {"content": answer}, "finish_reason": None}]}
        self.reply("data: %s\n\ndata: [DONE]\n\n" % json.dumps(chunk), "text/event-stream")


class Server(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True


Server(SOCKET, Handler).serve_forever()
