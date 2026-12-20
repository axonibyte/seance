#!/bin/sh
# Tier 1 -- the planned hold's records (#6).
#
# A hold is a file per node under <state>/hold: set epoch, expiry epoch,
# operator, reason. These rows pin what the ladder reads: active, none,
# expired, unreadable -- four answers, and the fourth is neither of the first
# two.
#
# shellcheck disable=SC3043
set -u

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/harness.subr
. "$( dirname "$( realpath "$0" )" )/../lib/harness.subr"

SEANCE_ROOT=${T_ROOT}; export SEANCE_ROOT
# shellcheck source=../../lib/common.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/common.subr"
# shellcheck source=../../lib/policy.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/policy.subr"
# shellcheck source=../../lib/hold.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/hold.subr"

WORK=$( t_tmpdir )
SEANCE_STATE_DIR="${WORK}/state"; export SEANCE_STATE_DIR; mkdir -p "${SEANCE_STATE_DIR}"
NOW=1767225600

t_plan 18

t_rc 1 "no hold on a node nobody held" -- hold_state bravo "${NOW}"
t_rc 0 "a hold is set with an operator, a ttl and a reason" -- hold_set bravo cal 1800 "base upgrade" "${NOW}"
t_is "$( hold_read bravo )" "${NOW} $(( NOW + 1800 )) cal base upgrade" "and the record carries all four"
t_rc 0 "it is ACTIVE a second before it expires" -- hold_state bravo $(( NOW + 1799 ))
t_rc 2 "and EXPIRED at the expiry second: the boundary is the expiry" -- hold_state bravo $(( NOW + 1800 ))
t_like "$( hold_describe "$( hold_read bravo )" $(( NOW + 60 )) )" "^planned hold by cal since 20260101T000000Z, 1740s left \(base upgrade\)$" \
    "the description names the operator, when it was set, what is left and why"
t_like "$( hold_describe "$( hold_read bravo )" $(( NOW + 1900 )) )" "^hold by cal EXPIRED 100s ago \(base upgrade\)$" \
    "an expired one says by how much"
t_is "$( hold_list $(( NOW + 60 )) )" "bravo	active	planned hold by cal since 20260101T000000Z, 1740s left (base upgrade)" \
    "hold_list is node, state, description, tab separated"
t_is "$( hold_list $(( NOW + 1900 )) | cut -f2 )" "expired" "and reads expired once the clock has passed it"

t_rc 0 "a hold with no reason is fine" -- hold_set charlie ops 60 "" "${NOW}"
t_like "$( hold_describe "$( hold_read charlie )" "${NOW}" )" "^planned hold by ops since 20260101T000000Z, 60s left$" \
    "and the description has no empty parenthesis"
t_rc 2 "a ttl that is not a number is refused" -- hold_set delta ops abc "" "${NOW}"
t_rc 2 "a zero ttl is refused: a hold that expires as it is set holds nothing" -- hold_set delta ops 0 "" "${NOW}"
t_rc 1 "and nothing was written for delta" -- hold_read delta

printf 'garbage\n' > "${SEANCE_STATE_DIR}/hold/echo"
t_rc 3 "a record that does not parse is UNREADABLE, which is neither held nor not" -- hold_state echo "${NOW}"
t_is "$( hold_list "${NOW}" | awk -F'\t' '$1 == "echo" { print $2 }' )" "unreadable" "and hold_list says so by name"

t_rc 0 "release clears it" -- hold_clear bravo
t_rc 1 "and the node is no longer held" -- hold_state bravo "${NOW}"

t_done
