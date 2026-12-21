#!/bin/sh
# Subtitle Studio uninstaller for macOS.
#
# Removes the plugin files from the Aegisub user directory. Plugin data
# (settings, drafts, translation memory, logs) is kept unless --purge is given.
#
# Never touches /Applications/Aegisub.app.
#
# Usage:
#   ./installers/uninstall-macos.sh [--dry-run] [--purge]
#
# Environment:
#   SUBTITLE_STUDIO_AEGISUB_HOME   override the Aegisub user directory

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DRY_RUN=0
PURGE=0
for argument in "$@"; do
  case "$argument" in
    --dry-run)
      DRY_RUN=1
      ;;
    --purge)
      PURGE=1
      ;;
    -h | --help)
      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      printf 'uninstall-macos.sh: unknown argument: %s\n' "$argument" >&2
      exit 64
      ;;
  esac
done

detect_user_dir() {
  if [ -n "${SUBTITLE_STUDIO_AEGISUB_HOME:-}" ]; then
    printf '%s\n' "$SUBTITLE_STUDIO_AEGISUB_HOME"
    return
  fi
  if [ -d "$HOME/Library/Application Support/Aegisub" ]; then
    printf '%s\n' "$HOME/Library/Application Support/Aegisub"
    return
  fi
  if [ -d "$HOME/.aegisub" ]; then
    printf '%s\n' "$HOME/.aegisub"
    return
  fi
  printf '%s\n' "$HOME/Library/Application Support/Aegisub"
}

AEGISUB_HOME=$(detect_user_dir)
TARGET_AUTOLOAD="$AEGISUB_HOME/automation/autoload/subtitle-studio.lua"
TARGET_INCLUDE="$AEGISUB_HOME/automation/include/subtitle_studio"
DATA_DIR="$AEGISUB_HOME/automation/subtitle-studio"

case "$AEGISUB_HOME" in
  *.app | *.app/*)
    printf 'uninstall-macos.sh: refusing to touch an application bundle: %s\n' "$AEGISUB_HOME" >&2
    exit 1
    ;;
esac

run() {
  if [ "$DRY_RUN" = "1" ]; then
    printf 'would run: %s\n' "$*"
  else
    "$@"
  fi
}

printf 'Subtitle Studio uninstaller\n'
if [ "$DRY_RUN" = "1" ]; then
  printf '  mode: dry run (nothing will be removed)\n'
fi

if [ -f "$TARGET_AUTOLOAD" ]; then
  run rm -f "$TARGET_AUTOLOAD"
else
  printf '  not installed: %s\n' "$TARGET_AUTOLOAD"
fi

if [ -d "$TARGET_INCLUDE" ]; then
  run rm -rf "$TARGET_INCLUDE"
else
  printf '  not installed: %s\n' "$TARGET_INCLUDE"
fi

if [ "$PURGE" = "1" ]; then
  if [ -d "$DATA_DIR" ]; then
    run rm -rf "$DATA_DIR"
    printf '  removing settings, drafts, memory and logs: %s\n' "$DATA_DIR"
  else
    printf '  no plugin data at %s\n' "$DATA_DIR"
  fi
else
  printf '  keeping plugin data (settings, drafts, memory, logs) in:\n    %s\n' "$DATA_DIR"
  printf '  use --purge to delete it as well\n'
fi

if [ "$DRY_RUN" = "0" ]; then
  printf '\nDone. Restart Aegisub to unload the macros.\n'
fi
