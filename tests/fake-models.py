#!/usr/bin/python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Oculus Desktop Project
"""Stands in for the model service on its Unix socket, with fixed answers.

usage: fake-models.py SOCKET LOG_FILE

While SOCKET.none exists no model is installed. Requests go to LOG_FILE."""

import json
import os
import socketserver
import sys
from http.server import BaseHTTPRequestHandler

SOCKET, LOG = sys.argv[1], sys.argv[2]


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
