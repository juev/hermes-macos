#!/bin/sh
# The client's own code against a live dashboard: reads the tokens the app keeps in the Keychain, then
# lists the chats, searches, builds a transcript, downloads a delivered file and opens the socket.
#
#   scripts/smoke.sh address system|http://host:port|socks5://host:port
set -eu

cd "$(dirname "$0")/.."

if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
    echo "Usage: $0 address system|http://host:port|socks5://host:port" >&2
    exit 2
fi

HERMES_SERVER="$1" HERMES_ROUTE="$2" swift run --package-path Core --quiet hermes-live </dev/null
