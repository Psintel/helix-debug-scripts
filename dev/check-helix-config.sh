#!/usr/bin/env bash

HX="${HX:-hx}"
echo "== 1. Current directory (Helix searches upward from here): $(pwd)"
if [[ -f .helix/languages.toml ]]; then
  echo "== 2. Workspace config: found ($(wc -c < .helix/languages.toml) bytes)"
else
  echo "== 2. Workspace config: MISSING — nothing for Helix to read here"
fi
echo "== 3. Schema errors (a bad file here disables BOTH global and workspace config):"
if "$HX" --health languages 2>&1 >/dev/null | grep -a -q 'parsing\|missing\|expected'; then
  "$HX" --health languages 2>&1 >/dev/null | grep -a 'parsing\|missing\|expected' | sed 's/^/   /'
else
  echo "   (none — both config files are schema-valid)"
fi
echo "== 4. Global config: $HOME/.config/helix/languages.toml"
if [[ -f "$HOME/.config/helix/languages.toml" ]]; then
  sed 's/^/   /' "$HOME/.config/helix/languages.toml" | head -40
else
  echo "   (absent — that's fine)"
fi
echo "== 5. Debug adapter Helix resolves for rust (check the 'Debug adapter' column):"
"$HX" --health languages 2>/dev/null | awk 'NR==1 || $1=="rust"' | sed 's/^/   /'
