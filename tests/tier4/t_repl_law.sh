#!/bin/sh
# Tier 4 -- the replica law (canmount=noauto, no mountpoint of its own) is a law
# about FILESYSTEMS. A bhyve guest's disk is a zvol under the replica root, and a
# zvol has neither property: `zfs get canmount` answers "-" and `zfs set canmount`
# fails with "property does not apply to datasets of this type". Found live: one
# guest's replica went stale for seven hours because every tick's enforcement
# step died on the volume before the send.
#
# The remote half of repl_remote_enforce_law is a shell string run on the heir.
# Here seance_ssh runs it locally against a scripted zfs that has one filesystem
# and one volume under the root, and refuses the volume the way zfs(8) does.
#
# shellcheck disable=SC3043
#   'local' is not in POSIX sh but is implemented by FreeBSD /bin/sh (sh(1),
#   "local"); seance targets FreeBSD sh and nothing else (handoff §5).
set -u

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/harness.subr
. "$( dirname "$( realpath "$0" )" )/../lib/harness.subr"

SEANCE_ROOT=${T_ROOT}
export SEANCE_ROOT
# shellcheck source=../../lib/common.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/common.subr"
# shellcheck source=../../lib/policy.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/policy.subr"
# shellcheck source=../../lib/conf.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/conf.subr"
# shellcheck source=../../lib/transport.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/transport.subr"
# shellcheck source=../../lib/zfs.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/zfs.subr"
# shellcheck source=../../lib/repl.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/repl.subr"

WORK=$( t_tmpdir )
SHIM="${WORK}/bin"; mkdir -p "${SHIM}"
ZFSLOG="${WORK}/zfs.log"; : > "${ZFSLOG}"
export SEANCE_TEST_ZFSLOG="${ZFSLOG}"

# The heir's pool: standby0/alpha/arc01 (a filesystem) with arc01/dsk1.vhd (a
# volume) under it. Every property a fresh receive leaves is at its default.
cat > "${SHIM}/zfs" <<'EOF2'
#!/bin/sh
set -u
printf '%s\n' "$*" >> "${SEANCE_TEST_ZFSLOG}"
case "$*" in
    "list -H -o name -t filesystem -r "*)
        echo "standby0/alpha/arc01"; exit 0 ;;
    "list -H -o name -t filesystem,volume -r "*)
        echo "standby0/alpha/arc01"; echo "standby0/alpha/arc01/dsk1.vhd"; exit 0 ;;
    "get -H -o source mountpoint standby0/alpha/arc01/dsk1.vhd") echo "-"; exit 0 ;;
    "get -H -o source mountpoint "*) echo "inherited from standby0/alpha"; exit 0 ;;
    "get -H -o value canmount standby0/alpha/arc01/dsk1.vhd") echo "-"; exit 0 ;;
    "get -H -o value canmount "*) echo "on"; exit 0 ;;
    "get -H -o source canmount "*) echo "default"; exit 0 ;;
    "set canmount=noauto standby0/alpha/arc01/dsk1.vhd")
        echo "cannot set property for 'standby0/alpha/arc01/dsk1.vhd': 'canmount' does not apply to datasets of this type" >&2; exit 1 ;;
    "set canmount=noauto "*) exit 0 ;;
    "get -H -o value seance:guest "*) echo "arc01"; exit 0 ;;
    *) exit 0 ;;
esac
EOF2
chmod 0755 "${SHIM}/zfs"
PATH="${SHIM}:${PATH}"; export PATH

# The transport: run the heir's command string right here.
# shellcheck disable=SC2329
seance_ssh()
{
    sh -c "$2"
}

t_plan 8

OUT=$( repl_remote_enforce_law heir.example.net standby0/alpha/arc01 arc01 2>&1 )
RC=$?
t_is "${RC}" "0" "the law is enforced on a replica that has a zvol under it"
t_like "${OUT}" '^enforced canmount on standby0/alpha/arc01$' \
    "the filesystem gets canmount=noauto"
t_unlike "${OUT}" 'dsk1.vhd' \
    "and the volume is never mentioned, enforced or repaired"
t_like "$( cat "${ZFSLOG}" )" '^list -H -o name -t filesystem -r standby0/alpha/arc01$' \
    "the heir is asked for filesystems only"
t_unlike "$( cat "${ZFSLOG}" )" 'canmount.*dsk1.vhd' \
    "and zfs is never asked about canmount on the volume"

# A law that cannot be enforced on a FILESYSTEM fails the command (issue #11):
# before, the `exit 1` fired inside a piped `while` and the string ran on to
# its own `exit 0`, so a tick reported fine over an unenforced replica.
W_REFUSE_FS=1
export W_REFUSE_FS
cat > "${SHIM}/zfs" <<'EOF2'
#!/bin/sh
set -u
printf '%s\n' "$*" >> "${SEANCE_TEST_ZFSLOG}"
case "$*" in
    "list -H -o name -t filesystem -r "*) echo "standby0/alpha/arc01"; echo "standby0/alpha/arc01/sys"; exit 0 ;;
    "get -H -o source mountpoint "*) echo "inherited from standby0/alpha"; exit 0 ;;
    "get -H -o value canmount "*) echo "on"; exit 0 ;;
    "get -H -o source canmount "*) echo "default"; exit 0 ;;
    "set canmount=noauto standby0/alpha/arc01/sys") echo "cannot set property for 'standby0/alpha/arc01/sys': dataset is busy" >&2; exit 1 ;;
    "set canmount=noauto "*) exit 0 ;;
    "get -H -o value seance:guest "*) echo "arc01"; exit 0 ;;
    *) exit 0 ;;
esac
EOF2
chmod 0755 "${SHIM}/zfs"
: > "${ZFSLOG}"
OUT=$( repl_remote_enforce_law heir.example.net standby0/alpha/arc01 arc01 2>&1 )
RC=$?
t_is "${RC}" "1" "a filesystem whose canmount cannot be set fails the command"
t_like "${OUT}" "dataset is busy" "and zfs's own reason is what the caller sees"
t_unlike "${OUT}" "enforced canmount on standby0/alpha/arc01/sys" \
    "and the dataset that refused is not reported as enforced"

t_done
