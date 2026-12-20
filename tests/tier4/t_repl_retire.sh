#!/bin/sh
# Tier 4 -- orphan replicas are retired, not promoted (#4).
#
# THE DEFECT: the tick walks the guests THIS node has. A guest moved away by
# hand drops out of the walk and its replica under this node's key stays on
# every peer with seance:guest and a @seance-<home>-* lineage, which
# promote_estate reads as part of the dead node's estate. ~110 days later a
# `promote <home> --force` boots that copy next to the live guest. Observed on
# a three-node fleet; cleaned up by hand there.
#
# Here seance_ssh runs the peer's command locally against a scripted zfs whose
# standby root for this node holds: a replica of a guest this node still has
# (kept), a replica of a guest that left (RETIRED), the configuration mirror
# (never touched), and a replica that records no guest (left for verify to
# name). The renames zfs is asked for are the assertion.
#
# shellcheck disable=SC3043,SC2034
#   SC2034: REPL_PROBE_UP is lib/repl.subr's; the test sets it to script that code.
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
# shellcheck source=../../lib/notify.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/notify.subr"
# shellcheck source=../../lib/zfs.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/zfs.subr"
# shellcheck source=../../lib/lineage.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/lineage.subr"
# shellcheck source=../../lib/repl.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/repl.subr"

WORK=$( t_tmpdir )
SHIM="${WORK}/bin"; mkdir -p "${SHIM}"
ZFSLOG="${WORK}/zfs.log"; : > "${ZFSLOG}"
export SEANCE_TEST_ZFSLOG="${ZFSLOG}"
WORLD_DIR="${WORK}"; export WORLD_DIR

cat > "${SHIM}/zfs" <<'EOF2'
set -u
printf '%s\n' "$*" >> "${SEANCE_TEST_ZFSLOG}"
case "$*" in
    "list -H -o name standby0/alpha") exit 0 ;;
    "list -H -o name standby0/_retired/alpha") exit 1 ;;
    "list -H -d 1 -o name,seance:guest -t filesystem standby0/alpha")
        printf 'standby0/alpha\t-\n'
        printf 'standby0/alpha/web01-data\tweb01\n'
        printf 'standby0/alpha/gone01-data\tgone01\n'
        printf 'standby0/alpha/seance-sys\t-\n'
        printf 'standby0/alpha/nameless-data\t-\n'
        exit 0 ;;
    "create -p -o canmount=noauto -o mountpoint=none standby0/_retired/alpha") exit 0 ;;
    "rename standby0/alpha/gone01-data standby0/_retired/alpha/gone01-data-20260101T000000Z") exit 0 ;;
    "set seance:retired=20260101T000000Z seance:retired_from=alpha standby0/_retired/alpha/gone01-data-20260101T000000Z") exit 0 ;;
    *) echo "unexpected zfs $*" >&2; exit 1 ;;
esac
EOF2
chmod 0755 "${SHIM}/zfs"
cat > "${SHIM}/logger" <<'EOF2'
#!/bin/sh
printf '%s\n' "$*" >> "${WORLD_DIR}/logger.log"
EOF2
chmod 0755 "${SHIM}/logger"
PATH="${SHIM}:${PATH}"; export PATH

# shellcheck disable=SC2329
#   A seam: the code under test calls this, not this file.
seance_ssh() { sh -c "$2"; }

CONF="${WORK}/seance.conf"
cat > "${CONF}" <<'EOF2'
standby_root=standby0
node_alpha_nodename=alpha
node_alpha_mgmt=alpha-mgmt.example.net
node_alpha_heir=bravo
node_bravo_nodename=bravo
node_bravo_mgmt=bravo-mgmt.example.net
node_bravo_heir=alpha
EOF2
conf_load "${CONF}" || { t_plan 1; t_not_ok "the fixture configuration loads"; t_done; }

GUESTS="${WORK}/names"
printf 'web01\n' > "${GUESTS}"

t_plan 14

# ---------------------------------------------------------------------------
# the enumeration
# ---------------------------------------------------------------------------
OUT=$( repl_remote_children bravo-mgmt.example.net standby0/alpha )
t_rc 0 "the peer lists the children of this node's key" -- repl_remote_children bravo-mgmt.example.net standby0/alpha
t_like "${OUT}" "^standby0/alpha/web01-data	web01$" "each child comes back with its seance:guest"
t_unlike "${OUT}" "^standby0/alpha	" "and the root itself is not a child"
t_is "$( repl_remote_children bravo-mgmt.example.net standby0/_retired/alpha )" "" \
    "a root the peer does not have lists as nothing, rc 0"

# ---------------------------------------------------------------------------
# the dry run names, the real run renames
# ---------------------------------------------------------------------------
# repl_retire_orphans itself is exercised with the peer in the live cache,
# the way the tick calls it (the tick's own dry run never reaches this far:
# t_repl_probe.sh pins that a dry run touches no peer).
REPL_PROBE_UP=" bravo "
: > "${ZFSLOG}"
OUT=$( repl_retire_orphans alpha "${GUESTS}" 20260101T000000Z 1 )
t_like "${OUT}" "^would retire bravo:standby0/alpha/gone01-data \(guest gone01 is not on this node\)$" \
    "dry run: the orphan is named with its peer and the guest that left"
t_unlike "${OUT}" "web01-data" "the replica of a guest still here is not mentioned"
t_unlike "${OUT}" "seance-sys" "nor is the configuration mirror"
t_unlike "${OUT}" "nameless" "nor a replica that records no guest: that is verify's to name, not this one's to move"
t_unlike "$( cat "${ZFSLOG}" )" "^rename" "and a dry run renames nothing"

# the real run visits only peers the tick already reached: with the cache
# empty it touches nobody, with the peer in it it retires
: > "${ZFSLOG}"; REPL_PROBE_UP=""
OUT=$( repl_retire_orphans alpha "${GUESTS}" 20260101T000000Z 0 )
t_is "${OUT}" "" "a real run with no peer reached this tick retires nothing and asks nobody"
: > "${ZFSLOG}"; : > "${WORLD_DIR}/logger.log"; REPL_PROBE_UP=" bravo "
OUT=$( repl_retire_orphans alpha "${GUESTS}" 20260101T000000Z 0 )
t_like "${OUT}" "^retired bravo:standby0/alpha/gone01-data -> standby0/_retired/alpha/gone01-data-20260101T000000Z$" \
    "the real run retires it under _retired/<home>/<name>-<ts>, which no node key can collide with"
t_like "$( cat "${ZFSLOG}" )" "^create -p -o canmount=noauto -o mountpoint=none standby0/_retired/alpha$" \
    "the retirement parent is created with the shadow-mount law held"
t_like "$( cat "${ZFSLOG}" )" "^set seance:retired=20260101T000000Z seance:retired_from=alpha " \
    "and the dataset records when and from where it was retired"
t_unlike "$( cat "${ZFSLOG}" )" "^destroy" "nothing is destroyed: retire means rename"

t_done
