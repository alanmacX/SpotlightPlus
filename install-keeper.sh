#!/bin/zsh
set -eu
umask 077
dir="$HOME/Library/Application Support/SpotlightPlus"
label=io.github.spotlightplus.enhanced-siri-ui-state
domain="gui/$(id -u)"
agent="$HOME/Library/LaunchAgents/$label.plist"
binary="$dir/SpotlightPlusKeeper"
mkdir -p "$dir" "$HOME/Library/LaunchAgents"
stage=$(mktemp -d "$dir/.build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
/usr/bin/swiftc -O "${0:A:h}/Keeper.swift" -o "$stage/keeper"
"$stage/keeper" status
config="$stage/agent.plist"
plutil -create xml1 "$config"
plutil -insert Label -string "$label" "$config"
plutil -insert ProgramArguments -array "$config"
plutil -insert ProgramArguments.0 -string "$binary" "$config"
plutil -insert RunAtLoad -bool true "$config"
plutil -insert StartInterval -integer 60 "$config"
plutil -insert ProgramArguments.1 -string --agent "$config"
plutil -insert ThrottleInterval -integer 3 "$config"
plutil -insert LaunchEvents -xml '<dict>
  <key>com.apple.notifyd.matching</key><dict>
    <key>availability</key><dict>
      <key>Notification</key><string>com.apple.gms.availability.notification</string>
    </dict>
  </dict>
</dict>' "$config"
plutil -insert WatchPaths -array "$config"
plutil -insert WatchPaths.0 -string "$HOME/Library/Preferences/com.apple.gms.availability.plist" "$config"
# Campo normally saves preferences when quitting. This is only a wake hint:
# Keeper checks the actual launchd PID before deciding to restart anything.
plutil -insert WatchPaths.1 -string "$HOME/Library/Preferences/com.apple.campo.plist" "$config"
plutil -insert ProcessType -string Standard "$config"
plutil -insert LimitLoadToSessionType -string Aqua "$config"
for key in StandardOutPath StandardErrorPath; do
  plutil -insert "$key" -string "$dir/repair.log" "$config"
done
plutil -lint "$config"
launchctl bootout "$domain/$label" 2>/dev/null || true
mv -f "$stage/keeper" "$binary"
mv -f "$config" "$agent"
launchctl bootstrap "$domain" "$agent"
