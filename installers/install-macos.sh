#!/bin/sh
# Subtitle Studio installer for macOS.
#
# Installs the plugin into the Aegisub *user* directory only:
#
#   ~/Library/Application Support/Aegisub/automation/autoload/subtitle-studio.lua
#   ~/Library/Application Support/Aegisub/automation/include/subtitle_studio/…
#
# It never writes inside /Applications/Aegisub.app and never modifies the
# application bundle. If Aegisub is not installed the files are still placed in
# the standard user directory, so a later Aegisub install picks them up.
#
# Usage:
#   ./installers/install-macos.sh [--dry-run]
#
# Environment:
#   SUBTITLE_STUDIO_AEGISUB_HOME   override the Aegisub user directory
#                                  (for tests and portable installs)

set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)

DRY_RUN=0
for argument in "$@"; do
  case "$argument" in
    --dry-run)
      DRY_RUN=1
      ;;
    -h | --help)
      sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      printf 'install-macos.sh: unknown argument: %s\n' "$argument" >&2
      exit 64
      ;;
  esac
done

if [ ! -f "$REPO_ROOT/automation/autoload/subtitle-studio.lua" ]; then
  printf 'install-macos.sh: cannot find automation/autoload/subtitle-studio.lua\n' >&2
  printf 'run this script from a checkout of the repository\n' >&2
  exit 1
fi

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
AUTOLOAD="$AEGISUB_HOME/automation/autoload"
INCLUDE="$AEGISUB_HOME/automation/include"
TARGET_AUTOLOAD="$AUTOLOAD/subtitle-studio.lua"
TARGET_INCLUDE="$INCLUDE/subtitle_studio"

case "$AEGISUB_HOME" in
  *.app | *.app/*)
    printf 'install-macos.sh: refusing to write inside an application bundle: %s\n' "$AEGISUB_HOME" >&2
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

printf 'Subtitle Studio installer\n'
printf '  Aegisub user directory: %s\n' "$AEGISUB_HOME"
printf '  autoload entry point:   %s\n' "$TARGET_AUTOLOAD"
printf '  module directory:       %s\n' "$TARGET_INCLUDE"
if [ "$DRY_RUN" = "1" ]; then
  printf '  mode:                   dry run (nothing will be written)\n'
fi

run mkdir -p "$AUTOLOAD" "$INCLUDE"

# Replace only our own module directory; other automation scripts are left
# untouched.
if [ -d "$TARGET_INCLUDE" ]; then
  run rm -rf "$TARGET_INCLUDE"
fi

run cp -R "$REPO_ROOT/automation/include/subtitle_studio" "$TARGET_INCLUDE"
run cp "$REPO_ROOT/automation/autoload/subtitle-studio.lua" "$TARGET_AUTOLOAD"

if [ "$DRY_RUN" = "0" ]; then
  # Plugin data (settings, drafts, memory, logs) is created on first use by the
  # plugin itself, in this directory:
  printf '\nInstalled.\n'
  printf 'Restart Aegisub; the macros appear under the "Subtitle Studio" menu.\n'
  printf 'Plugin data will live in: %s/automation/subtitle-studio\n' "$AEGISUB_HOME"
else
  printf '\nDry run complete; Aegisub was not modified.\n'
fi
