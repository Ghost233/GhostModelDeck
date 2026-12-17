#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
flutter_sdk="${GMD_FLUTTER_SDK:-${JEV_FLUTTER_SDK:-$HOME/flutter}}"
[ -x "$flutter_sdk/bin/flutter" ] || { echo "Flutter SDK not found at $flutter_sdk/bin/flutter" >&2; exit 1; }
cd "$task_root"
jev_running_commands="$(/bin/ps -axo comm=)"
if /usr/bin/grep -Eq '/(GhostModelDeck|Ghost Model Deck)\.app/Contents/MacOS/(GhostModelDeck|Ghost Model Deck)$' <<< "$jev_running_commands"; then
  echo '请先通过 Cmd+Q 退出 Ghost Model Deck，再重新构建。' >&2
  exit 1
fi
export PUB_CACHE="$task_root/.tooling/pub-cache"
export XDG_CONFIG_HOME="$task_root/.tooling/config"
export CI=true
export FLUTTER_MACOS_ARM64_ONLY=true
"$flutter_sdk/bin/flutter" --suppress-analytics build macos --release --target lib/main.dart
open "$task_root/build/macos/Build/Products/Release/Ghost Model Deck.app"
