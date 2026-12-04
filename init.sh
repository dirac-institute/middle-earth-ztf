#!/bin/bash
# Host initialization for a Middle-earth service VM. Run as root; safe to re-run.
#
#   git clone <this repo> && cd middle-earth-ztf
#   sudo ./init.sh
#   podman compose up -d --build
#
# Only host-level concerns live here (checking the service account from IT's
# /root/VM.set, podman packages, the data directory, .env). Everything else
# belongs in the container image. The service account, SSH, and SELinux are provisioned by
# IT; this script does not change them.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$REPO_DIR/.env"
# Written by IT when the VM is provisioned and authoritative for the service
# account. tcsh syntax: `set VMUSER=astro-myservice`.
VM_SET=/root/VM.set
# Where the archive lives. The NFS share IT mounts for this service; set
# ZTF_DATA_ROOT in the environment to deploy against a test copy instead.
DATA_ROOT="${ZTF_DATA_ROOT:-/service/shire}"

WARNINGS=0
warn() { echo "WARNING: $*" >&2; WARNINGS=$((WARNINGS + 1)); }
die()  { echo "FATAL: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

# vmset NAME: the value of `set NAME=value` in VM.set, quotes removed. The
# file is parsed, never executed; lines of any other form are ignored.
vmset() {
    sed -n -E "s/^[[:space:]]*set[[:space:]]+$1=(\"([^\"]*)\"|'([^']*)'|([^[:space:]\"']*))[[:space:]]*\$/\2\3\4/p" \
        "$VM_SET" | tail -n 1
}
[ -r "$VM_SET" ] || die "$VM_SET not found. IT writes it when the VM is provisioned; it
       defines the service account (VMUSER, VMUID, VMGID). Ask PACS via help-astro@uw.edu."
SVC_USER="$(vmset VMUSER)"
SVC_UID="$(vmset VMUID)"
SVC_GID="$(vmset VMGID)"
VM_NAME="$(vmset VM)"
[[ "$SVC_USER" =~ ^[a-z_][a-z0-9_.-]*$ ]] || die "VMUSER in $VM_SET is missing or not a user name: '$SVC_USER'"
[[ "$SVC_UID" =~ ^[0-9]+$ ]] || die "VMUID in $VM_SET is missing or not a number: '$SVC_UID'"
[[ "$SVC_GID" =~ ^[0-9]+$ ]] || die "VMGID in $VM_SET is missing or not a number: '$SVC_GID'"

# ── Service account ────────────────────────────────────────────────────────
echo "== Service account =="
# The container runs as this uid. On a production VM the secrets directory is
# on a shared NFS mount exported with root_squash, meaning root cannot read
# mode-0600 files -- only the service account can. IT provisions the account
# and names it in VM.set; the two must agree. See SECRETS.md for the
# production story.
account_fail() {
    echo "FATAL: $*" >&2
    echo "$VM_SET and the accounts on this VM disagree; ask PACS via help-astro@uw.edu." >&2
    exit 1
}
have_user="$(getent passwd "$SVC_USER" || true)"
[ -n "$have_user" ] || account_fail "user $SVC_USER does not exist"
have_uid="$(echo "$have_user" | cut -d: -f3)"
have_gid="$(echo "$have_user" | cut -d: -f4)"
[ "$have_uid" = "$SVC_UID" ] \
    || account_fail "user $SVC_USER has uid $have_uid, VM.set says $SVC_UID"
[ "$have_gid" = "$SVC_GID" ] \
    || account_fail "user $SVC_USER has primary gid $have_gid, VM.set says $SVC_GID"
echo "  ok   user $SVC_USER ($SVC_UID:$SVC_GID) from $VM_SET exists"

# ── Packages ────────────────────────────────────────────────────────────────
echo
echo "== Packages =="
need=()
command -v podman >/dev/null || need+=(podman)
command -v podman-compose >/dev/null || need+=(podman-compose)
if [ ${#need[@]} -gt 0 ]; then
    rpm -q epel-release >/dev/null 2>&1 || dnf install -y epel-release
    dnf install -y "${need[@]}"
else
    echo "podman and podman-compose already installed"
fi
podman --version

# A compose restart policy only survives reboot if this unit is enabled.
systemctl enable --now podman-restart.service >/dev/null 2>&1 \
    && echo "podman-restart.service enabled" \
    || warn "could not enable podman-restart.service (containers won't restart at boot)"

# Boot order. podman-restart.service starts the containers at boot but waits
# only for the network, not for NFS. A container whose bind mount is on a
# share that isn't mounted yet (here /service/shire) fails to start, which
# fails the whole unit, and systemd then kills the other containers' conmon
# (this happened on middle-earth-gpu on 2026-11-19). So make it wait for
# remote-fs.target, which is reached once every network mount in /etc/fstab
# is mounted. Wants, not Requires: if a mount fails, podman still tries to
# start the containers, as it would without this. Same drop-in as
# middle-earth-service-example's init.sh.
BOOT_ORDER_DIR=/etc/systemd/system/podman-restart.service.d
BOOT_ORDER_FILE="$BOOT_ORDER_DIR/10-wait-for-network-mounts.conf"
want="# Written by init.sh in the service's repo; edit it there, not here.
[Unit]
Wants=remote-fs.target
After=remote-fs.target"
if [ "$(cat "$BOOT_ORDER_FILE" 2>/dev/null)" != "$want" ]; then
    install -d -m 0755 "$BOOT_ORDER_DIR"
    printf '%s\n' "$want" > "$BOOT_ORDER_FILE"
    systemctl daemon-reload
    echo "  ok   wrote $BOOT_ORDER_FILE"
fi
systemctl show -p After podman-restart.service | grep -qw 'remote-fs.target' \
    || die "podman-restart.service is not ordered after remote-fs.target; check $BOOT_ORDER_FILE"
echo "  ok   podman-restart.service starts after network mounts (remote-fs.target)"

# remote-fs.target doesn't wait for every network mount: systemd leaves out
# ones marked nofail or noauto. Check each network mount in fstab is one it
# waits for. An x-systemd.automount entry is fine either way: its automount
# point is set up before local-fs.target, and reading under it waits for the
# share to mount, so there we check the automount unit instead.
# findmnt --fstab lists fstab entries; --raw escapes spaces in paths.
fstab_mounts="$(findmnt --fstab --noheadings --raw -o TARGET,FSTYPE,OPTIONS || true)"
while read -r target fstype options; do
    [ -n "$target" ] || continue
    # A network mount is one marked _netdev or with a network filesystem type.
    case ",$options," in
        *,_netdev,*) ;;
        *) case "$fstype" in
               nfs|nfs4|cifs|smb3|ceph|glusterfs|fuse.sshfs) ;;
               *) continue ;;  # a local filesystem
           esac ;;
    esac
    suffix=mount
    case ",$options," in *,x-systemd.automount,*) suffix=automount ;; esac
    # e.g. /service/shire -> service-shire.mount
    unit="$(systemd-escape --path --suffix="$suffix" "$target")"
    if systemctl show -p Before "$unit" | grep -qE '\b(remote|local)-fs\.target\b'; then
        echo "  ok   $target is mounted before podman starts containers"
    else
        warn "boot doesn't wait for $target (is it nofail or noauto in /etc/fstab?); containers using it may fail to start at boot"
    fi
done <<< "$fstab_mounts"

# ── Data directory ─────────────────────────────────────────────────────────
echo
echo "== Data directory ($DATA_ROOT) =="
# The share is exported with root_squash: root here is "nobody" there. Every
# check and every mkdir is done as the service account, which is also who the
# containers run as.
[ -d "$DATA_ROOT" ] || die "$DATA_ROOT does not exist. Is the share mounted? Ask PACS via help-astro@uw.edu."
# The archive is not owned by the service account: it keeps epyc's ownership
# and is shared through the group of the alerts directory (astro-ztf, mode
# 2775), of which IT makes the service account a member. The containers get
# that group through group_add in compose.yaml, and the checks below run with
# exactly the groups the containers will have: the primary group plus this one.
DATA_GID="$(stat -c %g "$DATA_ROOT/alerts" 2>/dev/null)" \
    || die "$DATA_ROOT/alerts does not exist. See DEPLOY.md, \"Preparing the data directory\"."
DATA_GROUP="$(getent group "$DATA_GID" | cut -d: -f1)"
DATA_GROUP="${DATA_GROUP:-$DATA_GID}"
if [ "$DATA_GID" != "$SVC_GID" ] && ! id -G "$SVC_USER" | tr ' ' '\n' | grep -qx "$DATA_GID"; then
    die "$DATA_ROOT/alerts belongs to group $DATA_GROUP ($DATA_GID), and $SVC_USER is not a member,
       so the archivist could not add tarballs. Ask PACS via help-astro@uw.edu to add
       $SVC_USER to $DATA_GROUP. See DEPLOY.md, \"Preparing the data directory\"."
fi
echo "  ok   $SVC_USER is in $DATA_GROUP ($DATA_GID), the group of alerts/"
as_svc() { setpriv --reuid="$SVC_UID" --regid="$SVC_GID" --groups="$DATA_GID" "$@"; }
for d in alerts/public alerts/partnership; do
    as_svc test -d "$DATA_ROOT/$d" \
        || die "$DATA_ROOT/$d is missing or $SVC_USER cannot read it. See DEPLOY.md, \"Preparing the data directory\"."
    as_svc test -w "$DATA_ROOT/$d" \
        || die "$SVC_USER cannot write to $DATA_ROOT/$d, so the archivist could not add tarballs.
       It should be group $DATA_GROUP with mode 2775. See DEPLOY.md, \"Preparing the data directory\"."
    if as_svc test -e "$DATA_ROOT/$d/MD5SUMS" && ! as_svc test -w "$DATA_ROOT/$d/MD5SUMS"; then
        # Not fatal: the archivist replaces MD5SUMS by rename, which needs only
        # the directory to be writable.
        warn "$DATA_ROOT/$d/MD5SUMS is not writable by $SVC_USER; it should be group $DATA_GROUP, mode 664"
    fi
    echo "  ok   $d is writable by $SVC_USER"
done
for d in scratch logs secrets; do
    if ! as_svc test -d "$DATA_ROOT/$d"; then
        as_svc mkdir -m 0755 "$DATA_ROOT/$d" \
            || die "could not create $DATA_ROOT/$d as $SVC_USER"
        echo "  ok   created $d"
    fi
    as_svc test -w "$DATA_ROOT/$d" || die "$SVC_USER cannot write to $DATA_ROOT/$d"
    echo "  ok   $d exists"
done
if as_svc test -r "$DATA_ROOT/secrets/htpasswd"; then
    echo "  ok   secrets/htpasswd is readable by $SVC_USER"
    mode="$(as_svc stat -c %a "$DATA_ROOT/secrets/htpasswd")"
    [ "$mode" = 600 ] || warn "secrets/htpasswd has mode $mode; it should be 600 (SECRETS.md)"
else
    die "$DATA_ROOT/secrets/htpasswd is missing or $SVC_USER cannot read it. Without it nobody
       can log in to /alerts/partnership. See SECRETS.md."
fi
if as_svc test -r "$DATA_ROOT/secrets/slack_webhook"; then
    echo "  ok   secrets/slack_webhook is present; failed nights will be posted to Slack"
else
    warn "no $DATA_ROOT/secrets/slack_webhook: a failed night will be logged but nobody will be told (SECRETS.md)"
fi

# ── Compose environment ────────────────────────────────────────────────────
echo
echo "== Compose environment =="
FQDN="$(hostname -f 2>/dev/null || hostname)"
case "$FQDN" in
    *.*) ;;
    *)   warn "hostname '$FQDN' is not fully qualified; check DNS and /etc/hosts" ;;
esac
# VM.set's VM is IT's short name for this VM. Nothing here depends on it, but
# a mismatch means VM.set may have been copied from another VM.
SHORT="$(hostname -s | tr '[:upper:]' '[:lower:]')"
[ -z "$VM_NAME" ] || [ "$VM_NAME" = "$SHORT" ] \
    || warn "VM.set says VM=$VM_NAME but the hostname is $SHORT; is $VM_SET from this VM?"
# .env is gitignored and derived: rewritten on every run from VM.set and the
# hostname, so podman compose can read them. Re-run init.sh rather than
# editing it.
cat > "$ENV_FILE" <<EOF
# Written by init.sh on every run; don't edit.
SVC_USER=$SVC_USER
SVC_UID=$SVC_UID
SVC_GID=$SVC_GID
DATA_GID=$DATA_GID
SVC_FQDN=$FQDN
ZTF_DATA_ROOT=$DATA_ROOT
EOF
echo "  ok   SVC_USER=$SVC_USER SVC_UID=$SVC_UID SVC_GID=$SVC_GID written to $ENV_FILE"
echo "  ok   DATA_GID=$DATA_GID ($DATA_GROUP) written to $ENV_FILE"
echo "  ok   SVC_FQDN=$FQDN written to $ENV_FILE"
echo "  ok   ZTF_DATA_ROOT=$DATA_ROOT written to $ENV_FILE"

echo
if [ "$WARNINGS" -gt 0 ]; then
    echo "init complete with $WARNINGS warning(s)."
else
    echo "init complete."
fi
echo "Next: podman compose up -d --build --force-recreate   (see DEPLOY.md, \"Deploying a change\")"
