#!/bin/sh
# herdr-show <file>: opens a file in the viewer of the Herdr app (phone or
# tablet) for whoever is looking at this terminal. Run it inside a Herdr
# terminal. The app fetches the file over its own connection; nothing is
# uploaded anywhere else.
#
# How: it stamps the terminal with a "herdr.show" label, which the app hears
# as an event while it is connected. If the notifier is set up, it also sends
# a push so the file can be opened from a notification when the app is closed.
set -eu

[ $# -ge 1 ] || { echo "usage: herdr-show <file>" >&2; exit 2; }
f="$1"
[ -f "$f" ] || { echo "herdr-show: no such file: $f" >&2; exit 1; }
dir="$(cd "$(dirname "$f")" && pwd -P)"
abs="$dir/$(basename "$f")"

PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
command -v hc >/dev/null 2>&1 || { echo "herdr-show: hc was not found" >&2; exit 1; }
t="${HC_TERMINAL_ID:-}"
[ -n "$t" ] || { echo "herdr-show: run this inside a Herdr terminal (HC_TERMINAL_ID is not set)" >&2; exit 1; }

# <seconds>:<pid>:<path> -- the stamp makes showing the same file twice a change.
hc label "$t" "herdr.show=$(date +%s):$$:$abs" >/dev/null

notify="$HOME/.config/herdr-ios/herdr-notify.py"
if [ -f "$notify" ] && [ -f "$HOME/.config/herdr-ios/apns.json" ] && command -v python3 >/dev/null 2>&1; then
  (python3 "$notify" --show "$abs" "$t" >/dev/null 2>&1 &)
fi
echo "shown in Herdr: $abs"
