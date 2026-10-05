#!/usr/bin/env bash
# Install the Docker port allowlist (docker-allowlist.rules) into UFW.
#
#   sudo host/firewall/apply.sh             install or update, with automatic rollback
#   sudo host/firewall/apply.sh --check     exit 1 if the server differs from the repo
#   sudo host/firewall/apply.sh --rollback  restore the rules from before the last apply
#
# Safety: before reloading, a systemd timer is armed that restores the previous
# rules after 3 minutes. You confirm by typing "keep"; if you don't, or your SSH
# session dies, the old rules come back by themselves. See docs/runbook-firewall.md.

set -euo pipefail
cd "$(dirname "$0")"

RULES=/etc/ufw/after.rules
UFW_CONF=/etc/ufw/ufw.conf
BACKUP_DIR=/var/backups/reborn-firewall
BEGIN="# BEGIN reborn-cloud docker allowlist"
END="# END reborn-cloud docker allowlist"
TIMER=reborn-firewall-rollback
TIMEOUT=${TIMEOUT:-180}

die() { echo "firewall: $*" >&2; exit 1; }

# UFW has two notions of "on" (tested): `ufw status` reports the rules loaded
# right now; ENABLED in ufw.conf decides whether UFW starts at boot and whether
# `ufw reload` does anything. A failed reload silently sets ENABLED=no while
# status still says active, so the next reboot would come up without firewall.
enabled_at_boot() { grep -qx 'ENABLED=yes' "$UFW_CONF"; }

[ "$(id -u)" = 0 ] || die "run with sudo"
ufw status | grep -q '^Status: active' || die "UFW is not active"
enabled_at_boot || die "UFW is active now but would NOT start after a reboot ($UFW_CONF says ENABLED=no). Repair first: sudo ufw --force enable"

# The internet-facing interface: the one the default route uses.
IFACE=${IFACE:-$(ip route show default | awk '{print $5; exit}')}
[ -n "$IFACE" ] || die "cannot detect the internet-facing interface"

render()       { echo "$BEGIN"; sed "s/@IFACE@/$IFACE/g" docker-allowlist.rules; echo "$END"; }
installed()    { sed -n "/^$BEGIN\$/,/^$END\$/p" "$RULES"; }
without_ours() { sed "/^$BEGIN\$/,/^$END\$/d" "$RULES"; }

# Same number of DOCKER-USER rules in the kernel as in the file?
loaded_ok() {
    local want have
    want=$(grep -c '^-A DOCKER-USER' docker-allowlist.rules)
    have=$(iptables -S DOCKER-USER 2>/dev/null | grep -c '^-A DOCKER-USER' || true)
    [ "$want" = "$have" ]
}

# Restore a saved after.rules ($1). Emptying DOCKER-USER matters when the backup
# predates the allowlist: UFW only clears chains its files declare, so the
# allowlist would otherwise stay loaded until the next reboot (tested). Docker
# leaves the chain empty. `enable` repairs ENABLED=no; `reload` then loads the
# files, which `enable` alone doesn't do when UFW is already on (tested).
RESTORE_CMD="cat \"\$1\" > '$RULES' && iptables -F DOCKER-USER && ufw --force enable >/dev/null && ufw reload >/dev/null"
restore() { sh -c "$RESTORE_CMD" restore "$1"; }

case "${1:-}" in
    --check)
        if diff <(installed) <(render) >/dev/null; then
            loaded_ok || die "the repo's rules are in $RULES but not loaded (sudo ufw reload)"
            echo "firewall: matches the repo"; exit 0
        fi
        echo "firewall: differs from the repo (installed vs repo):"
        diff <(installed) <(render) || true
        exit 1 ;;
    --rollback)
        [ -f "$BACKUP_DIR/after.rules.last" ] || die "no backup in $BACKUP_DIR"
        systemctl stop "$TIMER.timer" 2>/dev/null || true
        restore "$BACKUP_DIR/after.rules.last"
        echo "firewall: restored the rules from before the last apply"
        exit 0 ;;
    "") ;;
    *) die "unknown option '$1'" ;;
esac

# An earlier apply is still waiting for confirmation (e.g. its session died).
# Let its rollback finish rather than interrupting it halfway.
if systemctl is-active --quiet "$TIMER.timer" || systemctl is-active --quiet "$TIMER.service"; then
    die "a rollback from an earlier apply is pending; wait until it has run (max ${TIMEOUT}s)"
fi

# Check the syntax before touching anything: a block UFW can't load would make
# `ufw reload` fail, and that silently disables UFW for the next boot (above).
render | grep -v '^# \(BEGIN\|END\) ' | iptables-restore --noflush --test \
    || die "docker-allowlist.rules has an error (above); nothing changed"

new=$(mktemp); trap 'rm -f "$new"' EXIT
{ without_ours; render; } > "$new"
if cmp -s "$new" "$RULES"; then
    loaded_ok || die "the rules are in $RULES but not loaded (sudo ufw reload)"
    echo "firewall: already up to date"; exit 0
fi

echo "Interface: $IFACE. Changes to $RULES:"
diff <(installed) <(render) || true
echo

mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
backup="$BACKUP_DIR/after.rules.$(date +%Y%m%d-%H%M%S)"
cp -p "$RULES" "$backup"
cp -p "$RULES" "$BACKUP_DIR/after.rules.last"

# Arm the rollback BEFORE changing anything. It runs outside this SSH session.
# AccuracySec: systemd otherwise fires timers up to a minute late (tested).
systemctl reset-failed "$TIMER.service" 2>/dev/null || true
systemd-run --quiet --unit="$TIMER" --on-active="${TIMEOUT}s" \
    --timer-property=AccuracySec=1s \
    /bin/sh -c "$RESTORE_CMD" restore "$backup" \
    || die "could not arm the rollback timer; nothing changed"

cat "$new" > "$RULES"      # cat, not cp: keeps the file's owner and mode
ufw reload >/dev/null || true
if ! enabled_at_boot || ! loaded_ok; then
    restore "$backup"; systemctl stop "$TIMER.timer" 2>/dev/null || true
    die "the new rules did not load; restored the previous ones"
fi

echo "New rules are active. Check now, from OUTSIDE the server, that what"
echo "should work still works (e.g. a second SSH login, the websites)."
echo "Without confirmation they are rolled back in ${TIMEOUT}s."
if read -r -t "$TIMEOUT" -p 'Type "keep" to keep them: ' answer && [ "$answer" = keep ]; then
    systemctl stop "$TIMER.timer"
    echo "firewall: kept. Previous rules saved as $backup"
else
    echo
    systemctl stop "$TIMER.timer" 2>/dev/null || true
    restore "$backup"
    echo "firewall: not confirmed, previous rules restored"
    exit 1
fi
