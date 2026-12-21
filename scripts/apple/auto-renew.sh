#!/bin/bash
# Keeps the free-account development build alive on the user's iPhone: re-signs and reinstalls it before
# the 7-day profile expires. Run by a user LaunchAgent every 4 hours; it exits in seconds unless a renewal
# is due (<= 4 days left). No resident process, no root, nothing published.
#
#   auto-renew.sh --install --device <udid>   install the LaunchAgent (and remember the iPhone)
#   auto-renew.sh --run [--force]             one check; --force renews even if not due
#   auto-renew.sh --status                    last result and profile expiry
#   auto-renew.sh --uninstall                 remove the LaunchAgent (keeps the log)
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

repository="$(cd "$(dirname "$0")/../.." && pwd)"
state="$HOME/Library/Application Support/WristBridge-renew"
label="dev.wristbridge.renew"
plist="$HOME/Library/LaunchAgents/$label.plist"
branch="development_codex"
# Renew with 4 days left: a Mac that sleeps for a couple of days still catches the window.
due_days=4
mkdir -p "$state"
log="$state/renew.log"

say() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$log"; }
notify() { osascript -e "display notification \"$1\" with title \"WristBridge\" sound name \"Basso\"" >/dev/null 2>&1 || true; }

# Xcode needs a signed-in Apple ID to issue the free profile; macOS updates sometimes sign it out.
xcode_account_present() {
    defaults export com.apple.dt.Xcode - 2>/dev/null | python3 -c '
import plistlib, sys
lists = plistlib.loads(sys.stdin.buffer.read()).get("DVTDeveloperAccountManagerAppleIDLists", {})
sys.exit(0 if any(lists.values()) else 1)'
}

install_agent() {
    local device="$1"
    printf '{"device": "%s", "branch": "%s"}\n' "$device" "$branch" > "$state/config.json"
    mkdir -p "$(dirname "$plist")"
    cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array>
        <string>/bin/bash</string><string>$repository/scripts/apple/auto-renew.sh</string><string>--run</string>
    </array>
    <key>StartInterval</key><integer>14400</integer>
    <key>RunAtLoad</key><true/>
    <key>ProcessType</key><string>Background</string>
    <key>LowPriorityIO</key><true/>
    <key>StandardOutPath</key><string>$state/launchd.out.log</string>
    <key>StandardErrorPath</key><string>$state/launchd.err.log</string>
</dict></plist>
EOF
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$plist"
    say "INSTALLED: LaunchAgent $label (every 4 h)"
}

uninstall_agent() {
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$plist"
    git -C "$repository" worktree remove --force "$state/src" 2>/dev/null || true
    say "UNINSTALLED: LaunchAgent removed"
}

days_left() {
    python3 - "$state/last.json" <<'PY'
import json, sys
from datetime import datetime, timezone
try:
    expires = datetime.fromisoformat(json.load(open(sys.argv[1]))['profileExpiresAt'])
    print(f"{(expires - datetime.now(timezone.utc)).total_seconds() / 86400:.1f}")
except Exception:
    print("-1")
PY
}

run_once() {
    local force="$1"
    [[ -f "$state/config.json" ]] || { say "FAIL: not installed (use --install --device <udid>)"; exit 1; }
    # One run at a time: launchd and a manual --run must not build into the same folder.
    mkdir "$state/lock" 2>/dev/null || { say "SKIP: another renewal is running"; exit 0; }
    trap 'rmdir "$state/lock" 2>/dev/null || true' EXIT
    local left device
    left="$(days_left)"
    device="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["device"])' "$state/config.json")"
    if [[ "$force" != "1" ]] && python3 -c "import sys; sys.exit(0 if float('$left') > $due_days else 1)"; then
        say "OK: profile valid for $left more days; nothing to do"
        return
    fi
    if ! xcode_account_present; then
        say "FAIL: Xcode is not signed in to an Apple ID (Xcode > Settings > Accounts); nothing changed"
        notify "No se pudo renovar: Xcode cerró tu sesión de Apple. Abre Xcode > Ajustes > Cuentas e inicia sesión."
        exit 1
    fi
    say "RENEW: $left days left; building $branch"
    # A separate worktree of the last commit: never builds someone's uncommitted work.
    local src="$state/src" output="$state/candidate"
    if [[ ! -d "$src/.git" && ! -f "$src/.git" ]]; then
        git -C "$repository" worktree add --force --detach "$src" "$branch" >> "$log" 2>&1
    fi
    git -C "$src" checkout --quiet --detach "$(git -C "$repository" rev-parse "$branch")"
    cp "$repository/apps/ios/Signing.local.xcconfig" "$src/apps/ios/" 2>/dev/null || true
    # Xcode reuses its cached profile until it expires, which would reinstall the same expiry date.
    # Move WristBridge's cached profile aside so -allowProvisioningUpdates issues a fresh 7-day one.
    python3 - "$state/old-profiles" <<'PY' >> "$log" 2>&1
import glob, os, plistlib, shutil, subprocess, sys
aside = sys.argv[1]
os.makedirs(aside, exist_ok=True)
for folder in ("~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles"):
    for path in glob.glob(os.path.expanduser(folder) + "/*"):
        decoded = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True).stdout
        try:
            identifier = plistlib.loads(decoded)["Entitlements"].get("application-identifier", "")
        except Exception:
            continue
        if ".dev.wristbridge.iphone" in identifier:
            shutil.move(path, os.path.join(aside, os.path.basename(path)))
            print("moved cached WristBridge profile aside")
PY
    rm -rf "$output"
    if ! bash "$src/scripts/apple/prepare-release.sh" "$output" >> "$log" 2>&1; then
        say "FAIL: build or signing failed (see $output/build.local.log)"
        notify "No se pudo renovar la app (falló la compilación). Revisa el registro."
        exit 1
    fi
    if python3 "$src/scripts/apple/install-candidate.py" "$output" --device "$device" >> "$log" 2>&1; then
        cp "$output/candidate.json" "$state/last.json"
        say "PASS: installed $(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["version"], "("+d["build"]+") valid until", d["profileExpiresAt"])' "$output/candidate.json")"
        notify "App renovada en tu iPhone por 7 días más."
    else
        say "BLOCKED: iPhone not reachable or locked; will retry in 4 h"
        if python3 -c "import sys; sys.exit(0 if float('$left') < 0.5 else 1)"; then
            notify "La app del iPhone vence pronto: desbloquéalo cerca de la Mac, en la misma Wi-Fi."
        fi
    fi
}

case "${1:-}" in
    --install)
        [[ "${2:-}" == "--device" && -n "${3:-}" ]] || { echo "usage: $0 --install --device <udid>" >&2; exit 2; }
        install_agent "$3" ;;
    --uninstall) uninstall_agent ;;
    --run) run_once "$([[ "${2:-}" == "--force" ]] && echo 1 || echo 0)" ;;
    --status)
        echo "agent: $(launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 && echo loaded || echo not-loaded)"
        echo "days left: $(days_left)"
        tail -5 "$log" 2>/dev/null || true ;;
    *) sed -n 2,10p "$0"; exit 2 ;;
esac
