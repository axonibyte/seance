#!/bin/sh
# Tier 4 -- verify names orphan replicas, and the hosted helpers they rest on (#4).
#
# From the STANDBY side: this node holds <standby_root>/<peer>/* and has asked
# <peer> what it hosts. A replica whose seance:guest the peer no longer has at
# all is an orphan and is named; a replica of a guest the peer still has (held
# or running) is not; the configuration mirror and a nameless replica are not
# judged here; and when the peer did not answer, NOTHING is said, because
# silence is not an empty estate.
#
# shellcheck disable=SC3043,SC2034
#   SC2034: VERIFY_WARN/PASS/FAIL is lib/verify.subr's; the test sets it to script that code.
set -u

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/harness.subr
. "$( dirname "$( realpath "$0" )" )/../lib/harness.subr"

SEANCE_ROOT=${T_ROOT}
export SEANCE_ROOT

for _l in common policy conf transport notify zfs lineage repl adapter gate verify; do
    # shellcheck disable=SC1090
    . "${T_ROOT}/lib/${_l}.subr"
done

WORK=$( t_tmpdir )
SHIM="${WORK}/bin"; mkdir -p "${SHIM}"
cat > "${SHIM}/zfs" <<'EOF2'
set -u
case "$*" in
    "list -H -o name standby0/alpha") exit 0 ;;
    "list -H -o name -t filesystem,volume -d 1 -r standby0/alpha")
        printf 'standby0/alpha\nstandby0/alpha/web01-data\nstandby0/alpha/gone01-data\nstandby0/alpha/seance-sys\nstandby0/alpha/nameless-data\n'; exit 0 ;;
    "get -H -o value seance:guest standby0/alpha/web01-data") echo web01; exit 0 ;;
    "get -H -o value seance:guest standby0/alpha/gone01-data") echo gone01; exit 0 ;;
    "get -H -o value seance:guest standby0/alpha/nameless-data") echo "-"; exit 0 ;;
    "get -H -o value written "*) echo 0; exit 0 ;;
    *) echo "unexpected zfs $*" >&2; exit 1 ;;
esac
EOF2
chmod 0755 "${SHIM}/zfs"
PATH="${SHIM}:${PATH}"; export PATH

# The shim answers zfs_children's exact invocation (zfs.subr) and nothing else:
# if the library asks another way the shim says so and the test fails loudly.

HOSTED="${WORK}/hosted.alpha"
TAB=$( printf '\t.' ); TAB=${TAB%.}

t_plan 12

# --- the helpers -------------------------------------------------------------
printf 'peer\talpha\tanswered\nhost\talpha\tweb01\t1\t0\nhost\talpha\theld01\t0\t1\n' > "${HOSTED}"
t_rc 0 "hosted_answered: alpha answered" -- hosted_answered "${HOSTED}" alpha
t_rc 1 "hosted_answered: bravo (no record) did not" -- hosted_answered "${HOSTED}" bravo
t_is "$( hosted_by "${HOSTED}" web01 )" "alpha running=1" "hosted_by names the peer and whether it runs"
t_rc 1 "a HELD registration is not hosting" -- hosted_by "${HOSTED}" held01
t_rc 1 "an unknown guest is hosted by nobody" -- hosted_by "${HOSTED}" gone01
t_is "$( hosted_names "${HOSTED}" alpha | tr '\n' ' ' )" "web01 held01 " \
    "hosted_names is every registration, held or not: the set a replica must belong to"

# --- the check ---------------------------------------------------------------
VERIFY_WARN=0; VERIFY_PASS=0; VERIFY_FAIL=0
OUT=$( verify_replica_identity standby0 alpha "${HOSTED}" 2>&1 )
t_like "${OUT}" "^WARN replica: standby0/alpha/gone01-data belongs to gone01, which alpha no longer hosts: an ORPHAN" \
    "a replica of a guest the peer no longer has is named as an orphan"
t_like "${OUT}" 'seance repl" on alpha retires it' "and the remedy names the verb and the node"
t_unlike "${OUT}" "web01-data belongs" "a replica of a guest the peer still hosts is not"
t_unlike "${OUT}" "nameless-data belongs" "a replica recording no guest is left to the identity warning, not called an orphan"

printf 'peer\talpha\tfailed\n' > "${HOSTED}"
OUT=$( verify_replica_identity standby0 alpha "${HOSTED}" 2>&1 )
t_unlike "${OUT}" "ORPHAN" "when the peer did not answer, no replica is called an orphan: silence is not an empty estate"
OUT=$( verify_replica_identity standby0 alpha 2>&1 )
t_unlike "${OUT}" "ORPHAN" "and with no hosted records at all the check says nothing"

t_done
