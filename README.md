# Oculus Mail

The mail app of Oculus Desktop (`com.oculusdesktop.mail`): conversations over Evolution Data Server, with optional
help from the model that runs on your computer (Ask, search in plain words, hints for mail that may need a reply).

Oculus Mail is a fork of [elementary Mail](https://github.com/elementary/mail), based on upstream commit `698f80e5`
(after 8.0.2). It is versioned with the platform. Upstream changes are merged by hand:

```bash
git fetch upstream
git merge upstream/master
```

Changes are not sent to elementary.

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
