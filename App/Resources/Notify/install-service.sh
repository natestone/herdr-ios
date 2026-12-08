#!/bin/sh
# Runs herdr-notify as a service that restarts itself and survives reboots:
# a launchd agent on macOS, a systemd user service on Linux, and a plain
# background process where neither is available. Run it on the box, after
# herdr-notify.py is in ~/.config/herdr-ios. The app's Settings →
# Notifications → "Set up" and scripts/install-notifier.sh both run this file.
set -eu

d="$HOME/.config/herdr-ios"
script="$d/herdr-notify.py"
[ -f "$script" ] || { echo "herdr-notify.py is not in $d" >&2; exit 1; }

# A service starts with a bare PATH, so find python3 now and hand the service
# the places hc and python usually live.
PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
py="$(command -v python3 || true)"
[ -n "$py" ] || { echo "python3 was not found on this machine" >&2; exit 1; }

background() {
  pkill -f herdr-notify.py 2>/dev/null || true
  nohup "$py" "$script" >"$d/notify.log" 2>&1 &
  echo "started in the background (will not restart after a reboot)"
}

xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

case "$(uname -s)" in
Darwin)
  label="dev.herdr.ios.notify"
  agents="$HOME/Library/LaunchAgents"
  plist="$agents/$label.plist"
  mkdir -p "$agents"
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml "$py")</string>
    <string>$(xml "$script")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$(xml "$PATH")</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$(xml "$d/notify.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$d/notify.log")</string>
</dict>
</plist>
EOF
  uid="$(id -u)"
  pkill -f herdr-notify.py 2>/dev/null || true
  # gui/<uid> exists while the user is logged in at the Mac; user/<uid> is the
  # fallback for a Mac reached only over SSH.
  for domain in "gui/$uid" "user/$uid"; do
    launchctl bootout "$domain/$label" 2>/dev/null || true
  done
  if launchctl bootstrap "gui/$uid" "$plist" 2>/dev/null; then
    echo "started as a launchd agent ($label)"
  elif launchctl bootstrap "user/$uid" "$plist" 2>/dev/null; then
    echo "started as a launchd agent ($label); it starts again at the next login"
  else
    background
  fi
  ;;
*)
  if systemctl --user show-environment >/dev/null 2>&1; then
    mkdir -p "$HOME/.config/systemd/user"
    cat > "$HOME/.config/systemd/user/herdr-notify.service" <<EOF
[Unit]
Description=Herdr for iOS push notifications
After=network-online.target

[Service]
ExecStart=/usr/bin/env python3 %h/.config/herdr-ios/herdr-notify.py
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable herdr-notify >/dev/null 2>&1 || true
    systemctl --user restart herdr-notify
    echo "started as a systemd user service (herdr-notify)"
  else
    background
  fi
  ;;
esac
