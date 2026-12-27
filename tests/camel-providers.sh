#!/bin/sh
# usage: camel-providers.sh <system provider folder> <built IMAP provider> <its .urls file> <folder to make>
# A folder of Camel providers for the tests: the system's, with the IMAP one replaced by the one built here
set -e
rm -rf "$4"
mkdir -p "$4"
for file in "$1"/*; do
    ln -s "$file" "$4/$(basename "$file")"
done
ln -sf "$2" "$4/libcamelimapx.so"
ln -sf "$3" "$4/libcamelimapx.urls"
