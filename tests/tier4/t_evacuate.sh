#!/bin/sh
# Tier 4 -- the planned move (#6): seance evacuate, driven end to end.
#
# The real evacuate_run against the mock adapter, a scripted ssh peer and
# real lag records. Two seams are stood in: this node's own verify (its suite
# is tests/tier4/t_verify_*.sh) and the final replication tick (tests/tier4/
# t_repl*.sh). Everything else -- target choice, the freshness refusal, the
# hold/stop order, the remote promote and its verdict, the rollback, the
# record, the fleet hold -- is measured here from the logs the pieces leave.
#
# shellcheck disable=SC3043
set -u

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/harness.subr
. "$( dirname "$( realpath "$0" )" )/../lib/harness.subr"

SEANCE_ROOT=${T_ROOT}; export SEANCE_ROOT
for _l in common policy conf transport notify zfs lineage repl gate hold promote verify evacuate; do
    # shellcheck disable=SC1090
    . "${T_ROOT}/lib/${_l}.subr"
done
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../mock-adapter.subr
. "${T_ROOT}/tests/mock-adapter.subr"

TAB=$( printf '\t.' ); TAB=${TAB%.}
SEANCE_TMP_REGISTRY=$( t_tmpdir )/registry; : > "${SEANCE_TMP_REGISTRY}"; export SEANCE_TMP_REGISTRY
t_at_exit 'seance_tmp_cleanup'

SHIM=$( t_tmpdir )/bin; mkdir -p "${SHIM}"
cat > "${SHIM}/ssh" <<'EOF2'
set -u
prev=""; cur=""
for a in "$@"; do prev=${cur}; cur=$a; done
addr=${prev#*@}; cmd=${cur}
printf '%s\n' "${cmd}" >> "${WORLD_DIR}/ssh.log"
case " ${WORLD_SSH_ALIVE:-} " in *" ${addr} "*) ;; *) echo "ssh: connect to host ${addr}: Connection refused" >&2; exit 255 ;; esac
case "${cmd}" in
    "exit 0") exit 0 ;;
    "seance verify")
        if [ "${WORLD_TARGET_VERIFY:-ok}" = "fail" ]; then echo "FAIL standby: something"; echo "verify: 3 pass, 0 warn, 1 FAIL"; exit 1; fi
        echo "verify: 30 pass, 0 warn, 0 FAIL"; exit 0 ;;
    "seance promote alpha --guest "*" --evacuation")
        g=${cmd#seance promote alpha --guest }; g=${g%% *}
        if [ "${WORLD_PROMOTE:-ok}" = "fail" ]; then
            echo "rung 1 planned: abort — alpha reports ${g} running=1 held=0; a planned move needs it held and stopped there first"
            echo "promote: stopped at rung 1 planned — abort"; exit 1
        fi
        echo "rung 1 debounce: n/a (planned) — a planned move: alpha is alive and asked for this"
        echo "  ${g}: lineage proceed -- newest replica fresh"
        echo "promote: 1 of 1 guest(s) promoted from alpha — evidence planned:cal, disposition proceed"; exit 0 ;;
    "seance hold-node alpha --local "*) echo "hold: ${addr%%-mgmt*} ok"; exit 0 ;;
    *) echo "unexpected ssh command: ${cmd}" >&2; exit 1 ;;
esac
EOF2
chmod 0755 "${SHIM}/ssh"
cat > "${SHIM}/logger" <<'EOF2'
#!/bin/sh
printf '%s\n' "$*" >> "${WORLD_DIR}/logger.log"
EOF2
chmod 0755 "${SHIM}/logger"
PATH="${SHIM}:${PATH}"; export PATH

CONF=$( t_tmpdir )/seance.conf
cat > "${CONF}" <<'EOF2'
cadence=900
staleness_max=2700
standby_root=standby0
node_alpha_nodename=alpha
node_alpha_mgmt=alpha-mgmt.example.net
node_alpha_heir=bravo
node_alpha_heir2=charlie
node_bravo_nodename=bravo
node_bravo_mgmt=bravo-mgmt.example.net
node_bravo_heir=alpha
node_charlie_nodename=charlie
node_charlie_mgmt=charlie-mgmt.example.net
node_charlie_heir=alpha
EOF2
conf_load "${CONF}" || { echo "the fixture configuration did not load" >&2; exit 2; }
SEANCE_MOCK_NODE=alpha; SEANCE_MOCK_WORKDIR=$( t_tmpdir )/workdir; mkdir -p "${SEANCE_MOCK_WORKDIR}"; export SEANCE_MOCK_NODE SEANCE_MOCK_WORKDIR

# the seams
VERIFY_LOCAL=ok
# shellcheck disable=SC2329
#   A seam: the code under test calls this, not this file.
evacuate_verify_local() { if [ "${VERIFY_LOCAL}" = ok ]; then echo "verify: 30 pass, 0 warn, 0 FAIL"; return 0; fi; echo "FAIL gate: the unit is missing"; echo "verify: 29 pass, 0 warn, 1 FAIL"; return 1; }
TICK=ok
# shellcheck disable=SC2329
#   A seam: the code under test calls this, not this file.
evacuate_final_tick() { printf 'tick %s %s\n' "$1" "$2" >> "${WORLD_DIR}/tick.log"; if [ "${TICK}" = ok ]; then echo "repl: 1 guests x 1 pairs, 1 ok, 0 failed, 0 skipped, 0 in progress"; return 0; fi; echo "repl: 1 guests x 1 pairs, 0 ok, 1 failed, 0 skipped, 0 in progress"; return 1; }
# shellcheck disable=SC2329
#   A seam: the code under test calls this, not this file.
promote_operator() { echo cal; }

NOW=$( pol_now )
FRESH=$( pol_epoch_to_ts $(( NOW - 600 )) )
STALE=$( pol_epoch_to_ts $(( NOW - 9000 )) )

world()
{
    WORLD_DIR=$( t_tmpdir ); export WORLD_DIR
    WORLD_SSH_ALIVE="bravo-mgmt.example.net charlie-mgmt.example.net"; export WORLD_SSH_ALIVE
    WORLD_PROMOTE=ok; WORLD_TARGET_VERIFY=ok; export WORLD_PROMOTE WORLD_TARGET_VERIFY
    SEANCE_STATE_DIR="${WORLD_DIR}/state"; export SEANCE_STATE_DIR; mkdir -p "${SEANCE_STATE_DIR}"
    SEANCE_MOCK_LOG="${WORLD_DIR}/mock.log"; SEANCE_MOCK_SCRIPT="${WORLD_DIR}/mock.script"; export SEANCE_MOCK_LOG SEANCE_MOCK_SCRIPT
    : > "${SEANCE_MOCK_LOG}"; : > "${SEANCE_MOCK_SCRIPT}"; : > "${WORLD_DIR}/ssh.log"; : > "${WORLD_DIR}/tick.log"
    repl_lag_write web01 bravo "${FRESH}" "${NOW}" 0
    repl_lag_write web01 charlie "${FRESH}" "${NOW}" 0
    repl_lag_write db01 bravo "${STALE}" "${NOW}" 0
    VERIFY_LOCAL=ok; TICK=ok
}
run() { OUT=$( evacuate_run "$1" "$2" "$3" 7200 2>&1 ); RC=$?; }
mocklog() { awk -v g="$1" '$2 == g { print $1 }' "${SEANCE_MOCK_LOG}" | tr '\n' ' '; }

t_plan 31

# --- the happy move of one guest -------------------------------------------
world; run web01 "" 0
t_is "${RC}" "0" "one fresh guest to a clean heir: exit 0"
t_like "${OUT}" '^evacuate: web01 -> bravo$' "the first heir that answers is the target when none is named"
t_is "$( mocklog web01 )" "adapter_guest_held adapter_guest_hold adapter_guest_stop " \
    "the adapter is asked: held? then hold, then stop -- in that order, and nothing else"
t_like "$( cat "${WORLD_DIR}/tick.log" )" '^tick web01 bravo$' "the final tick is for that guest to that peer"
t_is "$( awk '/tick|promote/ { print $1 }' "${WORLD_DIR}/tick.log" "${WORLD_DIR}/ssh.log" | grep -c . )" "2" "and exactly one promote follows it"
t_like "$( cat "${WORLD_DIR}/ssh.log" )" '^seance promote alpha --guest web01 --evacuation$' \
    "the target is asked to promote with --evacuation: the home as the witness, no --force"
t_like "${OUT}" "^  moved web01 -> bravo \(recorded in succession.log, evidence planned:cal\)$" "the move is reported with its evidence"
t_like "$( cat "${SEANCE_STATE_DIR}/succession.log" )" "^web01${TAB}alpha${TAB}bravo${TAB}[0-9]{8}T[0-9]{6}Z${TAB}planned:cal$" \
    "and recorded: guest, old home, new home, when, planned:<operator>"
t_like "$( cat "${WORLD_DIR}/ssh.log" )" '^seance hold-node alpha --local --operator .cal. --ttl 7200' "then every peer is asked to hold alpha"
t_rc 0 "and this node holds itself too" -- hold_state alpha "${NOW}"
t_like "${OUT}" '^evacuate: 1 guest\(s\) moved, 0 failed; alpha is under a planned hold for 7200s\. Reboot when ready' \
    "the verdict says what moved, that the hold stands, and what to do next"
t_like "$( cat "${WORLD_DIR}/ssh.log" )" '^seance verify$' "the target was asked to verify first"

# --- the order of refusals, each before anything is touched ----------------
world; VERIFY_LOCAL=fail; run web01 "" 0
t_is "${RC}" "1" "a FAIL in this node's own verify refuses the move"
t_like "${OUT}" '^evacuate: REFUSED -- verify reports FAIL on this node' "and says so first"
t_is "$( mocklog web01 )" "" "and the guest was not touched"

world; WORLD_TARGET_VERIFY=fail; run web01 "" 0
t_is "${RC}" "1" "a FAIL on the target refuses the move"
t_like "${OUT}" '^evacuate: bravo is not clean \(seance verify exited 1 there\)' "naming the target"
t_is "$( mocklog web01 )" "" "and nothing was held or stopped"

world; run db01 "" 0
t_is "${RC}" "1" "a guest whose replica on the target is stale is refused"
t_like "${OUT}" "^evacuate: db01's replica on bravo is [0-9]+s old, past staleness_max 2700s; .*seance repl --guest db01 --peer bravo --now" \
    "with the age, the threshold and the one command that fixes it"
t_unlike "$( mocklog db01 )" "adapter_guest_stop" "and it keeps running here"

world; run arc01 "" 0
t_is "${RC}" "1" "a guest already held here is refused: it is hosted elsewhere"
t_like "${OUT}" '^evacuate: arc01 is already held here' "and says why"

world; run web01 delta 0
t_is "${RC}" "2" "--to a node not in the configuration is a usage error"

world; run web01 charlie 0
t_is "${RC}" "0" "--to an heir in the succession is honoured"
t_like "${OUT}" '^evacuate: web01 -> charlie$' "and the move goes there"

# --- rollback: the target refuses after the guest was stopped here ---------
world; WORLD_PROMOTE=fail; run web01 "" 0
t_is "${RC}" "1" "a target that does not promote fails the move"
t_is "$( mocklog web01 )" "adapter_guest_held adapter_guest_hold adapter_guest_stop adapter_guest_release adapter_guest_start " \
    "and the guest is released and started here again: the home is alive, so the rollback is local"
t_like "${OUT}" '^  rollback: web01 released and started here again$' "and the verdict says so"
t_rc 1 "and no hold is set: nothing moved, so the reboot is not safe yet" -- hold_state alpha "${NOW}"

# --- dry run ---------------------------------------------------------------
world; run "" "" 1
t_like "${OUT}" '^would move web01 -> bravo: hold, stop, final tick, promote --evacuation there$' \
    "a dry run names each move without making it"

t_done
