#!/usr/bin/env bash
# Licence texts added to the staged notices after scripts/package-stage.sh,
# which stays as reviewed (packaging/linux/v0119-review-inputs.json binds its
# SHA-256). The manifest's stage command runs this right after it.
#
#   scripts/package-stage-notices.sh STAGE_ROOT
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
stage_root="${1:?usage: package-stage-notices.sh STAGE_ROOT}"
case "$stage_root" in /*) ;; *) stage_root="$repo_root/$stage_root" ;; esac
licenses="$stage_root/metadata/licenses"
die() { echo "package-stage-notices: $*" >&2; exit 1; }

# gdnc is GPL-2.0-or-later: the GNUstep tools' notice, which package-stage.sh
# writes with the GPL version 3 text, also gets the version 2 text.
tools="$licenses/GNUstep-tools.txt"
gpl2="$repo_root/packaging/linux/licenses/GPL-2.0.txt"
[ -f "$tools" ] || die "no $tools; run scripts/package-stage.sh first"
[ -f "$gpl2" ] || die "license text not found: $gpl2"
grep -q "GNU GENERAL PUBLIC LICENSE" "$tools" || die "$tools has no GPL text"
if ! grep -q "Version 2, June 1991" "$tools"; then
  { printf '\n'; cat "$gpl2"; } >> "$tools"
fi
printf 'package-stage-notices: added the GPL version 2 text to %s\n' "${tools#"$stage_root"/}"
