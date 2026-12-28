# Oculus Mail

The mail app of Oculus Desktop (`com.oculusdesktop.mail`): conversations over Evolution Data Server, with optional
help from the model that runs on your computer (Ask, search in plain words, hints for mail that may need a reply).

Oculus Mail originated as [elementary Mail](https://github.com/elementary/mail), has been heavily modified and is maintained by Oculus. It started from upstream commit `698f80e5`
(after 8.0.2). It is versioned with the platform. Upstream changes are merged by hand:

```bash
git fetch upstream
git merge upstream/master
```

Changes are not sent to elementary.

## AI Inbox

An optional page, turned on from its own entry in the sidebar, that reads the last 7 days of every inbox with the best
chat model installed and lists up to 20 suggested to-dos and 6 topics to catch up on. It updates about once an hour
while Mail runs; on battery, only while the page is on screen. Junk, deleted and encrypted messages are left out. Conversations are sorted by
sender and subject first, and only those that may need you are read in full. While it is on, Mail saves the week's mail
on this computer in the background.

Some IMAP servers make every request wait (Gmail has been seen to take 10 seconds for each), and Camel asks for one
message per request. Mail therefore builds Camel's IMAP provider itself, from Evolution Data Server's source with a
patch that fetches many messages with one command (`subprojects/`), and its Flatpak uses that one in place of the
Platform's. The version there, and in the manifest, follows the Platform's Evolution Data Server.
Results, reminders, finished tasks and ratings are kept in `ai-inbox.db` in the app's data folder. Turning it off
deletes the results and notes; the ratings stay. A model can be wrong, and the page only shows what it wrote: it
follows no links and takes no action from a message.

## Building

It builds against the Oculus Platform and SDK 27.0:

```bash
flatpak run org.flatpak.Builder --user --install --force-clean build-flatpak com.oculusdesktop.mail.yml
```

## Tests

```bash
meson setup build
meson test -C build
```
