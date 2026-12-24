#!/bin/sh
# Tier 1 -- the backup configuration: what config --check refuses, what the
# verb refuses, and what restic is handed (lib/backup.subr, lib/conf.subr).
#
# shellcheck disable=SC3043
set -u

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/harness.subr
. "$( dirname "$( realpath "$0" )" )/../lib/harness.subr"

SEANCE_ROOT=${T_ROOT}; export SEANCE_ROOT
for _l in common policy conf transport notify zfs lineage repl gate hold backup; do
    # shellcheck disable=SC1090
    . "${T_ROOT}/lib/${_l}.subr"
done
SEANCE="${T_ROOT}/bin/seance"

WORK=$( t_tmpdir )
SEANCE_TMP_REGISTRY="${WORK}/registry"; : > "${SEANCE_TMP_REGISTRY}"; export SEANCE_TMP_REGISTRY
t_at_exit 'seance_tmp_cleanup'

BASE="cadence=900
node_alpha_nodename=alpha
node_alpha_mgmt=alpha-mgmt.example.net
node_alpha_heir=bravo
node_bravo_nodename=bravo
node_bravo_mgmt=bravo-mgmt.example.net
node_bravo_heir=alpha"

# load <extra lines...>  -- a config of BASE plus the given lines, loaded.
load()
{
    local _l
    { printf '%s\n' "${BASE}"; for _l in "$@"; do printf '%s\n' "${_l}"; done; } > "${WORK}/c.conf"
    conf_load "${WORK}/c.conf"
}

check_says()
{
    conf_check 2>&1 | grep -c -- "$1"
}

t_plan 68

# --- defaults -------------------------------------------------------------
load
t_is "$( conf_effective backup_restic )" "restic" "backup_restic defaults to restic"
t_is "$( conf_effective backup_label )" "seance" "backup_label defaults to seance"
t_is "$( conf_effective backup_node_paths )" "/etc /usr/local/etc /boot/loader.conf /var/cron/tabs" "backup_node_paths has a default worth having"
t_is "$( backup_keep )" "--keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 3" "the keep policy defaults to 7/4/12/3"
t_rc 0 "a guest with nothing said is backed up" -- backup_guest_enabled web01
t_rc 1 "config --check does not require any backup key" -- sh -c 'conf_check | grep -q FAIL'

# --- the per-guest flag ---------------------------------------------------
load "guest_web01_backup=no"
t_rc 1 "backup=no opts the guest out" -- backup_guest_enabled web01
t_rc 0 "and leaves the others in" -- backup_guest_enabled db01
t_is "$( check_says PASS )" "1" "yes/no is valid"
load "guest_web01_backup=maybe"
t_is "$( check_says 'guest web01: backup must be yes or no' )" "1" "anything else is refused by name"

# --- backup_exclude: one dataset off the off-site copy ----------------------
#
# The knob keeps ONE dataset of a guest out of the off-site stream while the
# guest is still backed up. Every refusal below is a spelling that would
# otherwise fail quietly rather than loudly.
load "guest_web01_backup_exclude=dsk2.vhd"
t_is "$( check_says PASS )" "1" "a dataset tail is valid"
t_rc 0 "and the dataset it names is excluded" -- \
    backup_dataset_excluded web01 pool0/web01 pool0/web01/dsk2.vhd
t_rc 1 "while its siblings are not" -- \
    backup_dataset_excluded web01 pool0/web01 pool0/web01/dsk1.vhd
t_rc 1 "and the guest's ROOT never is, whatever the list says" -- \
    backup_dataset_excluded web01 pool0/web01 pool0/web01

load "guest_web01_backup_exclude=dsk2.vhd dsk3.vhd"
t_rc 0 "a space-separated list excludes the first" -- \
    backup_dataset_excluded web01 pool0/web01 pool0/web01/dsk2.vhd
t_rc 0 "and the second" -- \
    backup_dataset_excluded web01 pool0/web01 pool0/web01/dsk3.vhd

load "guest_web01_backup_exclude="
t_is "$( check_says 'backup_exclude is set to nothing' )" "1" \
    "an empty value is refused: the line was meant to say something"

load "guest_web01_backup_exclude=/pool0/web01/dsk2.vhd"
t_is "$( check_says 'is a path' )" "1" \
    "a full dataset path is refused -- it is not portable and would match nothing"

load "guest_web01_backup_exclude=web01"
t_is "$( check_says "names the" )" "1" \
    "naming the guest's own root is refused and points at backup=no"

load "guest_web01_backup_exclude=dsk2.vhd@seance-alpha-1"
t_is "$( check_says 'names a' )" "1" "a snapshot is refused: it takes a dataset tail"

load "guest_web01_backup=no
guest_web01_backup_exclude=dsk2.vhd"
t_is "$( check_says 'excludes nothing from a guest that is not backed up' )" "1" \
    "backup=no plus an exclude list is called out as redundant rather than ignored"

# --- shape checks ----------------------------------------------------------
load "backup_repo=sftp:u@h:p"
t_is "$( check_says 'backup_repo is set without backup_password_file' )" "1" "a repository without a password file is refused"
load "backup_repo=sftp:u@h:p" "backup_password_file=${WORK}/pw"
t_is "$( check_says PASS )" "1" "a repository with one passes"
load "backup_repo=sftp:u@h:p" "backup_password_file=${WORK}/pw" "backup_node_repo=sftp:u@h:n"
t_is "$( check_says 'backup_node_repo is set without backup_node_password_file' )" "1" "a node repository without its own password file is refused: the guest one is not reused silently"
load "backup_repo=sftp:u@h:p" "backup_password_file=${WORK}/pw" "backup_keep_daily=-1"
t_is "$( check_says 'backup_keep_daily: "-1" is not a non-negative integer' )" "1" "keeps are non-negative integers"
load "backup_keep_yearly=101"
t_is "$( check_says 'backup_keep_yearly: 101 is outside 0..100' )" "1" "and ranged"
load "backup_keep_daily=0"
t_is "$( check_says PASS )" "1" "zero is a legal keep"
load "backup_label=two words"
t_is "$( check_says 'backup_label must be a single non-empty word' )" "1" "the label is one word"
load "backup_node_paths="
t_is "$( check_says 'backup_node_paths is set to nothing' )" "1" "empty node paths are refused rather than meaning nothing"

# --- what restic is handed ---------------------------------------------------
load "backup_repo=sftp:backup@archive.example.net:archives/x" "backup_password_file=${WORK}/pw"
( backup_repo_env guest && printf '%s|%s|%s\n' "${RESTIC_REPOSITORY}" "${RESTIC_PASSWORD_FILE}" "${BACKUP_SFTP_CMD}" ) > "${WORK}/env"
t_is "$( cat "${WORK}/env" )" "sftp:backup@archive.example.net:archives/x|${WORK}/pw|" \
    "the guest repository and password file are exported; no key and no options means restic's own ssh"
load "backup_repo=sftp:backup@archive.example.net:archives/x" "backup_password_file=${WORK}/pw" \
     "backup_ssh_key=${WORK}/k" "backup_ssh_opts=-o UserKnownHostsFile=${WORK}/kh -p 2222"
( backup_repo_env guest && printf '%s\n' "${BACKUP_SFTP_CMD}" ) > "${WORK}/env"
t_is "$( cat "${WORK}/env" )" "ssh -i ${WORK}/k -o UserKnownHostsFile=${WORK}/kh -p 2222 backup@archive.example.net -s sftp" \
    "a key and options become restic's sftp command, aimed at the user@host before the first colon"
( backup_repo_env node && printf '%s|%s\n' "${RESTIC_REPOSITORY}" "${RESTIC_PASSWORD_FILE}" ) > "${WORK}/env"
t_is "$( cat "${WORK}/env" )" "sftp:backup@archive.example.net:archives/x|${WORK}/pw" "with no node repository the node step uses the guest one"
load "backup_repo=sftp:backup@archive.example.net:archives/x" "backup_password_file=${WORK}/pw" \
     "backup_ssh_key=${WORK}/k" \
     "backup_node_repo=sftp:nodes@archive.example.net:archives/n" "backup_node_password_file=${WORK}/npw"
( backup_repo_env node && printf '%s|%s|%s\n' "${RESTIC_REPOSITORY}" "${RESTIC_PASSWORD_FILE}" "${BACKUP_SFTP_CMD}" ) > "${WORK}/env"
t_is "$( cat "${WORK}/env" )" "sftp:nodes@archive.example.net:archives/n|${WORK}/npw|ssh -i ${WORK}/k nodes@archive.example.net -s sftp" \
    "a node repository has its own password file and inherits the guest key"
load "backup_repo=/srv/restic" "backup_password_file=${WORK}/pw" "backup_ssh_key=${WORK}/k"
( backup_repo_env guest && printf '[%s]\n' "${BACKUP_SFTP_CMD}" ) > "${WORK}/env"
t_is "$( cat "${WORK}/env" )" "[]" "a key configured against a non-sftp repository is ignored: there is no ssh to hand it to"
load
t_rc 2 "no repository at all is a contract error for the verb" -- backup_repo_env guest
load "backup_password_file=${WORK}/pw"
t_rc 2 "a password file without a repository is still no repository" -- backup_repo_env guest

# --- restic's argument list carries the sftp command as ONE word -----------
SHIM="${WORK}/bin"; mkdir -p "${SHIM}"
cat > "${SHIM}/restic" <<'EOF2'
for a in "$@"; do printf '[%s]\n' "$a"; done
EOF2
chmod 0755 "${SHIM}/restic"
load "backup_repo=sftp:backup@archive.example.net:archives/x" "backup_password_file=${WORK}/pw" "backup_ssh_key=${WORK}/k" "backup_restic=${SHIM}/restic"
# shellcheck disable=SC2034
#   BACKUP_RESTIC is read by backup_restic, in the same subshell.
OUT=$( backup_repo_env guest && BACKUP_RESTIC=$( conf_effective backup_restic ) && backup_restic snapshots --tag x )
t_is "${OUT}" "[-o]
[sftp.command=ssh -i ${WORK}/k backup@archive.example.net -s sftp]
[snapshots]
[--tag]
[x]" "restic receives -o and one sftp.command argument, spaces and all, then the verb's own arguments"

# --- standalone: one backup-only node ---------------------------------------
ONE="cadence=900
node_alpha_nodename=alpha
node_alpha_mgmt=alpha-mgmt.example.net"
printf '%s\n' "${ONE}" > "${WORK}/one.conf"; conf_load "${WORK}/one.conf"
t_is "$( check_says 'only one node is configured: a witness-less cluster of one is not a cluster (a backup-only node says standalone=yes)' )" "1" \
    "one node without standalone is still refused, and the refusal names the way out"
printf '%s\nstandalone=yes\n' "${ONE}" > "${WORK}/one.conf"; conf_load "${WORK}/one.conf"
t_is "$( check_says PASS )" "1" "one node with standalone=yes passes"
t_rc 0 "and conf_standalone says so" -- conf_standalone
load "standalone=yes"
t_is "$( check_says 'standalone=yes with 2 nodes: a standalone node has no peers' )" "1" "two nodes with standalone=yes is a contradiction, refused"
load "standalone=maybe"
t_is "$( check_says 'standalone must be yes or no' )" "1" "and the value is yes or no"
load
t_rc 1 "a fleet is not standalone" -- conf_standalone
t_is "$( conf_effective standalone )" "no" "standalone defaults to no"

# --- the dispatcher ---------------------------------------------------------
printf '%s\n' "${BASE}" > "${WORK}/d.conf"
SEANCE_ADAPTER="${T_ROOT}/tests/mock-adapter.subr"; export SEANCE_ADAPTER
SEANCE_MOCK_NODE=alpha; SEANCE_MOCK_WORKDIR="${WORK}/wd"; export SEANCE_MOCK_NODE SEANCE_MOCK_WORKDIR; mkdir -p "${WORK}/wd"
SEANCE_STATE_DIR="${WORK}/state"; SEANCE_RUN_DIR="${WORK}/run"; export SEANCE_STATE_DIR SEANCE_RUN_DIR; mkdir -p "${WORK}/state" "${WORK}/run"
SEANCE_BACKUP_METRICS="${WORK}/nowhere/m.prom"; export SEANCE_BACKUP_METRICS

env SEANCE_CONF="${WORK}/d.conf" sh "${SEANCE}" backup --dry-run > "${WORK}/out" 2> "${WORK}/err"
t_is "$?" "2" "seance backup with no backup_repo is a contract error"
t_like "$( cat "${WORK}/err" )" "backup_repo is not set: there is no repository to back up into" "that names the key"
env SEANCE_CONF="${WORK}/d.conf" sh "${SEANCE}" config --check > "${WORK}/out" 2>&1
t_is "$?" "0" "while config --check on the same file passes: not backing up is allowed"

env SEANCE_CONF="${WORK}/d.conf" sh "${SEANCE}" backup --guest web01 --node-only > "${WORK}/out" 2> "${WORK}/err"
t_is "$?" "2" "--guest with --node-only is refused"
t_like "$( cat "${WORK}/err" )" "name different work; pick one" "and says why"
env SEANCE_CONF="${WORK}/d.conf" sh "${SEANCE}" backup --exorcise > "${WORK}/out" 2> "${WORK}/err"
t_is "$?" "2" "an unknown flag is a usage error"
t_like "$( cat "${WORK}/err" )" "backup: unknown argument: --exorcise" "named"

{ printf '%s\n' "${BASE}"; printf 'backup_repo=sftp:backup@archive.example.net:archives/x\nbackup_password_file=%s/pw\n' "${WORK}"; } > "${WORK}/e.conf"
env SEANCE_CONF="${WORK}/e.conf" sh "${SEANCE}" backup --dry-run > "${WORK}/out" 2> "${WORK}/err"
t_is "$?" "0" "a dry run through the dispatcher, with a repository configured, works without restic installed"
t_like "$( cat "${WORK}/out" )" "backup: dry run, 3 guest\(s\) would be sent, 0 skipped, 0 cannot be decided; nothing was sent, no peer was asked" \
    "and reaches the verdict line"
t_rc 1 "a dry run writes no metrics" -- test -e "${SEANCE_BACKUP_METRICS}"

# --- a standalone node refuses the failover verbs ---------------------------
{ printf '%s\nstandalone=yes\n' "${ONE}"; printf 'backup_repo=sftp:backup@archive.example.net:archives/x\nbackup_password_file=%s/pw\n' "${WORK}"; } > "${WORK}/s.conf"
env SEANCE_CONF="${WORK}/s.conf" sh "${SEANCE}" config --check > "${WORK}/out" 2>&1
t_is "$?" "0" "a standalone configuration passes config --check through the dispatcher"
for _v in "repl --dry-run" "status" "verify" "promote bravo --guest web01" "failback web01" "evacuate --dry-run" "hold-node alpha" "release-node alpha" "gate --check" "placement --remote"; do
    # shellcheck disable=SC2086
    env SEANCE_CONF="${WORK}/s.conf" sh "${SEANCE}" ${_v} > "${WORK}/out" 2> "${WORK}/err"
    _rc=$?
    _first=${_v%% *}
    t_is "${_rc}:$( grep -c "standalone node: not applicable" "${WORK}/err" )" "2:1" \
        "seance ${_v} on a standalone node refuses with rc 2 and says why"
done
env SEANCE_CONF="${WORK}/s.conf" sh "${SEANCE}" placement > "${WORK}/out" 2> "${WORK}/err"
t_is "$?" "0" "placement without --remote is a local answer and still works"
env SEANCE_CONF="${WORK}/s.conf" sh "${SEANCE}" backup --dry-run > "${WORK}/out" 2> "${WORK}/err"
t_is "$?" "0" "and backup --dry-run runs"
t_like "$( cat "${WORK}/out" )" "backup arc01: would send \(stopped at home, standalone node\)" "with a stopped guest its own, no peer check to skip"

t_done
