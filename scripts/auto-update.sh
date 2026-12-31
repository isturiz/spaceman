#!/usr/bin/env bash
# Keeps this fork on upstream's published Blood betas, unattended.
#
# A LaunchAgent runs it every hour. When a new beta is out, it finds the commit that beta was built
# from, hands it to update-fork.sh, and posts a notification with the outcome. A failure before
# publishing puts `main` and `blood` back; the installed app only ever changes to one that starts.
#
# Usage:
#   scripts/auto-update.sh              Check once and update if there is a new beta.
#   scripts/auto-update.sh --install    Run it every hour from a LaunchAgent.
#   scripts/auto-update.sh --uninstall  Stop running it.
#   scripts/auto-update.sh --status     Show the last beta handled and the end of the log.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
manifest_url="${SPACEMAN_BETA_MANIFEST_URL:-https://anoma.ly/release/spaceman/desktop/beta.json}"
runs_url="${SPACEMAN_BETA_RUNS_URL:-https://api.github.com/repos/anomalyco/spaceman/actions/workflows/release.yml/runs?branch=blood&per_page=100}"
idle="${SPACEMAN_UPDATE_IDLE:-120}"
state="${SPACEMAN_UPDATE_STATE:-$HOME/.local/state/spaceman-fork}"
log="$state/auto-update.log"
label="local.spaceman-fork.auto-update"
plist="$HOME/Library/LaunchAgents/$label.plist"
max_attempts=3

note() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

notify() {
    note "notify: $1: $2"
    osascript -e 'on run argv' \
        -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name "Glass"' \
        -e 'end run' "$1" "$2" >/dev/null 2>&1 || note "could not post the notification"
}

# Posts a notification only the first time its key comes up.
notify_once() {
    local key="$1"
    grep -qxF "$key" "$state/notified" 2>/dev/null && return 0
    printf '%s\n' "$key" >> "$state/notified"
    notify "$2" "$3"
}

install_agent() {
    mkdir -p "$state" "$(dirname "$plist")"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>$root/scripts/auto-update.sh</string></array>
<key>EnvironmentVariables</key><dict>
<key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin</string>
</dict>
<key>StartInterval</key><integer>3600</integer>
<key>RunAtLoad</key><true/>
<key>StandardOutPath</key><string>$log</string>
<key>StandardErrorPath</key><string>$log</string>
</dict></plist>
PLIST
    plutil -lint "$plist" >/dev/null || exit 1
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$plist" || exit 1
    echo "$label checks for new betas every hour; log at $log"
}

case "${1:-}" in
    "") ;;
    --install) install_agent; exit 0 ;;
    --uninstall)
        launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
        rm -f "$plist"
        echo "$label stopped"
        exit 0
        ;;
    --status)
        echo "last beta handled: $(cat "$state/handled" 2>/dev/null || echo none)"
        launchctl print "gui/$(id -u)/$label" 2>/dev/null | grep -E '^\s*(state|runs|last exit code) =' || echo "not running from launchd"
        tail -n 15 "$log" 2>/dev/null
        exit 0
        ;;
    *) echo "usage: $0 [--install | --uninstall | --status]" >&2; exit 2 ;;
esac

update() {
    mkdir -p "$state"
    if [ "$(stat -f %z "$log" 2>/dev/null || echo 0)" -gt 1048576 ]; then
        tail -c 262144 "$log" > "$log.1"
        : > "$log"
    fi
    cd "$root" || return 1

    # --- Is there a new beta? ------------------------------------------------
    local manifest version published
    manifest="$(curl -fsS -m 30 "$manifest_url" 2>/dev/null)" || return 0
    version="$(jq -r '.release.version // empty' <<<"$manifest" 2>/dev/null)"
    published="$(jq -r '.published_at // empty' <<<"$manifest" 2>/dev/null)"
    if [ -z "$version" ] || [ -z "$published" ]; then
        note "the beta manifest has no version or date"
        return 0
    fi
    [ "$version" != "$(cat "$state/handled" 2>/dev/null)" ] || return 0
    if jq -e --arg version "$version" '.release.revoked_versions // [] | index($version)' <<<"$manifest" >/dev/null; then
        note "$version was revoked; skipping it"
        return 0
    fi

    # --- Which commit is it? -------------------------------------------------
    # The manifest does not say, but exactly one successful release run was going on when it was
    # published, and that run knows its commit.
    local runs commit
    runs="$(curl -fsS -m 30 "$runs_url" 2>/dev/null)" || return 0
    commit="$(jq -r --arg at "$published" '
        [.workflow_runs[]
         | select(.conclusion == "success" and .created_at <= $at and .updated_at >= $at)
         | .head_sha] | unique | if length == 1 then .[0] else empty end' <<<"$runs" 2>/dev/null)"
    if [ -z "$commit" ]; then
        # Normal for a few minutes, while the run that published it finishes.
        note "no single release run matches $version ($published)"
        [ -f "$state/unmatched-$version" ] || touch "$state/unmatched-$version"
        if [ -n "$(find "$state/unmatched-$version" -mmin +1440 2>/dev/null)" ]; then
            notify_once "$version:unmatched" "Spaceman $version disponible" \
                "No pude averiguar su commit. Actualiza a mano con scripts/update-fork.sh."
        fi
        return 0
    fi
    rm -f "$state/unmatched-$version"

    # --- Can this checkout take it now? --------------------------------------
    git ls-remote --exit-code upstream refs/heads/blood >/dev/null 2>&1
    case "$?" in
        0) ;;
        2)
            notify_once "blood-gone" "Spaceman cambió de rama" \
                "La rama blood ya no existe en el repo original. Hay que ajustar el fork."
            return 0
            ;;
        *) return 0 ;;
    esac
    git fetch --quiet --no-tags upstream +blood:refs/remotes/upstream/blood || return 0
    git fetch --quiet --no-tags origin +main:refs/remotes/origin/main || return 0

    local owner busy=""
    owner="$(cat "$(git rev-parse --git-path update-fork.lock)/pid" 2>/dev/null || true)"
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
        note "another update is running (pid $owner)"
        return 0
    fi
    if [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]; then
        busy="hay un rebase a medias"
    elif [ "$(git branch --show-current)" != "main" ]; then
        busy="el repo no está en la rama main"
    elif [ -n "$(git status --porcelain)" ]; then
        busy="hay cambios sin commit"
    elif [ "$(git rev-parse main)" != "$(git rev-parse origin/main)" ]; then
        busy="main no coincide con la de GitHub"
    fi
    if [ -n "$busy" ]; then
        note "$version is waiting: $busy"
        notify_once "$version:busy" "Spaceman $version en espera" \
            "No la instalo todavía porque $busy. Lo reintento cada hora."
        return 0
    fi

    if git merge-base --is-ancestor "$commit" main; then
        note "$version (${commit:0:7}) is already in main"
        printf '%s\n' "$version" > "$state/handled"
        return 0
    fi

    # --- Update --------------------------------------------------------------
    local before mirror news code=0 attempts
    before="$(git rev-parse main)"
    mirror="$(git rev-parse blood)"
    news="$(git rev-list --count "main..$commit")"
    note "updating to $version (${commit:0:7}), $news new commit(s)"
    # shellcheck disable=SC2086
    "$root/scripts/update-fork.sh" --to "$commit" --wait-idle "$idle" ${SPACEMAN_UPDATE_ARGS:-} || code=$?

    if [ "$code" -eq 0 ]; then
        printf '%s\n' "$version" > "$state/handled"
        rm -f "$state/attempts"
        [ "$news" -eq 1 ] && news="1 novedad" || news="$news novedades"
        notify "Spaceman actualizado" "Instalé la $version con tus cambios ($news)."
        return 0
    fi

    git rebase --abort >/dev/null 2>&1 || true
    if [ "$(git rev-parse main)" != "$(git rev-parse origin/main)" ]; then
        # Not published: go back. `--keep` never discards an edit made in the meantime.
        git reset --quiet --keep "$before" && git branch --quiet --force blood "$mirror"
    fi
    case "$code" in
        2)
            printf '%s\n' "$version" > "$state/handled"
            notify "Spaceman $version choca con tus cambios" \
                "Sigues en la versión anterior. Hay que resolverlo con scripts/update-fork.sh."
            ;;
        3)
            printf '%s\n' "$version" > "$state/handled"
            notify "No pude instalar Spaceman $version" \
                "Está en tu fork, pero sigues usando la versión anterior. Detalles en $log"
            ;;
        *)
            # A download can fail too, so only a repeated failure counts.
            attempts="$(awk -v version="$version" '$1 == version { print $2 }' "$state/attempts" 2>/dev/null)"
            attempts=$((${attempts:-0} + 1))
            printf '%s %s\n' "$version" "$attempts" > "$state/attempts"
            note "attempt $attempts of $max_attempts failed (exit $code)"
            if [ "$attempts" -ge "$max_attempts" ]; then
                printf '%s\n' "$version" > "$state/handled"
                rm -f "$state/attempts"
                notify "Spaceman $version no pasó las pruebas" \
                    "Sigues en la versión anterior. Detalles en $log"
            fi
            ;;
    esac
}

update
exit
