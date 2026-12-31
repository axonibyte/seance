#!/bin/sh
# Tier 4 -- off-site backups: seance backup, driven end to end.
#
# The real backup_run against the mock adapter, with restic, zfs, pkg and ssh
# stood in by shims that LOG what they were asked and answer like the real
# thing. In-process rather than through bin/seance, because the dispatcher
# pins the base system ahead of PATH (D-171) and a shim could not stand in;
# the lock refusal is the one path that goes through lockf for real.
#
# What is measured is what reached restic -- which repository it was pointed
# at, which arguments, how many bytes on stdin -- and what the
# verb printed, because those are the two things an operator has: the verdict
# and the repository.
#
# The mock's world: node alpha, guests web01 (jail, running), db01 (bhyve,
# running), arc01 (jail, stopped). Peers bravo and charlie.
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
# shellcheck source=../mock-adapter.subr
# shellcheck disable=SC1091
. "${T_ROOT}/tests/mock-adapter.subr"
TAB=$( printf '\t.' ); TAB=${TAB%.}
SEANCE_TMP_REGISTRY=$( t_tmpdir )/registry; : > "${SEANCE_TMP_REGISTRY}"; export SEANCE_TMP_REGISTRY
t_at_exit 'seance_tmp_cleanup'

SHIM=$( t_tmpdir )/bin; mkdir -p "${SHIM}"

# restic: log "<RESTIC_REPOSITORY>\t<argv>" per invocation, and when asked for
# --stdin, consume it and log the byte count. The password file's CONTENT must
# never appear in the arguments, and RESTIC_PASSWORD must never be set.
cat > "${SHIM}/restic" <<'EOF2'
set -u
printf '%s\t%s\n' "${RESTIC_REPOSITORY:-UNSET}" "$*" >> "${WORLD_DIR}/restic.log"
[ -n "${RESTIC_PASSWORD:-}" ] && printf 'RESTIC_PASSWORD was set\n' >> "${WORLD_DIR}/restic.err"
printf '%s\n' "${RESTIC_PASSWORD_FILE:-UNSET}" >> "${WORLD_DIR}/restic.pwfile"
case " $* " in
    *" --stdin "*) n=$( wc -c | tr -d ' ' ); printf 'stdin %s bytes\n' "${n}" >> "${WORLD_DIR}/restic.log" ;;
esac
case "${WORLD_RESTIC:-ok}" in
    fail) echo "Fatal: unable to open repository" >&2; exit 1 ;;
    failpath:*)
        # One named dataset's upload fails, every time: the substring names it.
        case " $* " in *"${WORLD_RESTIC#failpath:}"*) echo "Fatal: unable to open repository" >&2; exit 1 ;; esac ;;
    failonce)
        # The measured transient: the repository is fine, the sftp session is
        # not. Fails the first upload of the run only.
        case " $* " in
            *" backup "*)
                if [ ! -f "${WORLD_DIR}/restic.failedonce" ]; then
                    : > "${WORLD_DIR}/restic.failedonce"
                    echo "Fatal: unable to open repository: unable to start the sftp session, error: error receiving version packet from server: server unexpectedly closed connection: unexpected EOF" >&2
                    exit 1
                fi ;;
        esac ;;
    failforget) case " $* " in *" forget "*) echo "Fatal: unable to create lock" >&2; exit 1 ;; esac ;;
esac
exit 0
EOF2

# zfs: the snapshot either succeeds, or (WORLD_ZFS_SNAP=exists) fails because
# the instant is already taken, in which case the listing confirms every
# dataset carries it. The world's datasets: pool0/web01, pool0/db01 and
# pool0/arc01 are filesystems, pool0/db01/dsk1.vhd is a volume; jails-data
# lives on pool0. A clone of a volume CREATES its device file under
# $BACKUP_ZVOL_DIR and a destroy removes it, so dd reads what the clone made
# and nothing else. Properties come back as the real `zfs get -Hp` would print
# them.
cat > "${SHIM}/zfs" <<'EOF2'
set -u
printf '%s\n' "$*" >> "${WORLD_DIR}/zfs.log"
case "$*" in
    "snapshot -r "*)
        if [ "${WORLD_ZFS_SNAP:-ok}" = exists ]; then echo "cannot create snapshot: dataset already exists" >&2; exit 1; fi
        [ "${WORLD_ZFS_SNAP:-ok}" = fail ] && { echo "cannot create snapshot: permission denied" >&2; exit 1; }
        exit 0 ;;
    "list -H -o name "*"@"*) [ "${WORLD_ZFS_SNAP:-ok}" = exists ] && exit 0; exit 1 ;;
    "list -H -o name "*"/jails-data") echo pool0; exit 0 ;;
    "list -H -o name pool0/seance-backup") exit 0 ;;
    "list -H -o name -r pool0/seance-backup")
        echo pool0/seance-backup
        [ -n "${WORLD_LEFTOVER:-}" ] && echo "pool0/seance-backup/${WORLD_LEFTOVER}"
        exit 0 ;;
    "get -H -o value type "*) case "$*" in *dsk1.vhd*) echo volume ;; *) echo filesystem ;; esac; exit 0 ;;
    "get -Hp -o property,value -s local,received all "*)
        # Only what is SET on the dataset: a volume's volsize, a filesystem's
        # mountpoint. compression is inherited from the pool here and
        # volblocksize is creation-time, so neither has a local source.
        [ "${WORLD_ZFS_PROPS:-ok}" = fail ] && exit 1
        case "$*" in *@*) exit 0 ;; esac
        case "$*" in *dsk1.vhd*) printf 'volsize\t42949672960\n' ;; *) printf 'mountpoint\t/usr/jails/jails-data/x\n' ;; esac
        exit 0 ;;
    "get -Hp -o property,value volsize,volblocksize,recordsize,compression "*)
        [ "${WORLD_ZFS_PROPS:-ok}" = fail ] && exit 1
        case "$*" in
            *dsk1.vhd*) printf 'volsize\t42949672960\nvolblocksize\t32768\nrecordsize\t-\ncompression\tlz4\n' ;;
            *) printf 'volsize\t-\nvolblocksize\t-\nrecordsize\t131072\ncompression\tlz4\n' ;;
        esac
        exit 0 ;;
    "clone -o readonly=on "*)
        case "${WORLD_ZFS_CLONE:-ok}" in fail) exit 1 ;; fail:*) case "$*" in *"${WORLD_ZFS_CLONE#fail:}"*) exit 1 ;; esac ;; esac
        for a in "$@"; do last=$a; done
        case "$*" in *"volmode=dev"*) mkdir -p "${BACKUP_ZVOL_DIR}/${last%/*}"; head -c 4096 /dev/zero > "${BACKUP_ZVOL_DIR}/${last}" ;; esac
        exit 0 ;;
    "destroy "*) for a in "$@"; do last=$a; done; rm -f "${BACKUP_ZVOL_DIR}/${last}" 2>/dev/null; exit 0 ;;
    "create -o mountpoint=none -o canmount=off pool0/seance-backup") exit 0 ;;
    *) echo "unexpected zfs $*" >&2; exit 1 ;;
esac
EOF2

# dd: reads the device the clone made; WORLD_DD=fail is a read error after
# restic has already been handed bytes, which is the failure the rc capture
# exists for.
cat > "${SHIM}/dd" <<'EOF2'
set -u
printf '%s\n' "$*" >> "${WORLD_DIR}/dd.log"
src=""; for a in "$@"; do case "$a" in if=*) src=${a#if=} ;; esac; done
[ -f "${src}" ] || { echo "dd: ${src}: No such file or directory" >&2; exit 1; }
cat "${src}"
[ "${WORLD_DD:-ok}" = fail ] && exit 1
exit 0
EOF2

# recordsleep: stands in for sleep(1) in the stream retry and writes each delay
# it was handed, so the backoff is measured by the numbers it ASKED FOR rather
# than by the line it logged. A script and not a shell function: the retry
# invokes it indirectly through ${BACKUP_STREAM_SLEEP_CMD}, which shellcheck
# cannot see (SC2329), and t_ladder.sh already stubs its sleep this way.
cat > "${SHIM}/recordsleep" <<'EOF2'
printf '%s\n' "$1" >> "${WORLD_DIR}/sleep.log"
exit 0
EOF2

cat > "${SHIM}/pkg" <<'EOF2'
set -u
printf '%s\n' "$*" >> "${WORLD_DIR}/pkg.log"
case "$*" in
    "prime-list") printf 'restic-0.18.0\nseance-0.7.0\n'; exit 0 ;;
    *) exit 1 ;;
esac
EOF2

# ssh: alive peers answer the hosted question from WORLD_HOSTED_<peer>; a
# dead one refuses the connection.
cat > "${SHIM}/ssh" <<'EOF2'
set -u
prev=""; cur=""
for a in "$@"; do prev=${cur}; cur=$a; done
addr=${prev#*@}; cmd=${cur}
printf '%s %s\n' "${addr}" "${cmd}" >> "${WORLD_DIR}/ssh.log"
case " ${WORLD_SSH_ALIVE:-} " in *" ${addr} "*) ;; *) echo "ssh: connect to host ${addr}: Connection refused" >&2; exit 255 ;; esac
case "${cmd}" in
    "exit 0") exit 0 ;;
    *"placement --hosted")
        peer=${addr%%-*}
        f="${WORLD_DIR}/hosted.${peer}"
        n=0
        if [ -f "${f}" ]; then cat "${f}"; n=$( wc -l < "${f}" | tr -d ' ' ); fi
        printf 'placement: hosted %s guest(s)\n' "${n}"; exit 0 ;;
    *) echo "unexpected ssh ${cmd}" >&2; exit 1 ;;
esac
EOF2
cat > "${SHIM}/logger" <<'EOF2'
exit 0
EOF2
chmod 0755 "${SHIM}"/*
PATH="${SHIM}:${PATH}"; export PATH

CONF_DIR=$( t_tmpdir )
PW="${CONF_DIR}/backup.pass"; printf 'hunter2-the-repository-password\n' > "${PW}"; chmod 0600 "${PW}"
NPW="${CONF_DIR}/node.pass"; printf 'node-repository-password\n' > "${NPW}"; chmod 0600 "${NPW}"

# write_conf [extra lines...]
write_conf()
{
    CONF="${CONF_DIR}/seance.conf"
    {
        cat <<EOF2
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
backup_repo=sftp:backup@archive.example.net:archives/site/cluster
backup_password_file=${PW}
backup_ssh_key=${CONF_DIR}/key
backup_ssh_opts=-o UserKnownHostsFile=${CONF_DIR}/kh
backup_node_paths=${CONF_DIR} /nonexistent/path
backup_mount_root=${CONF_DIR}/mnt
EOF2
        for _l in "$@"; do printf '%s\n' "${_l}"; done
    } > "${CONF}"
    conf_load "${CONF}" || { echo "the fixture configuration did not load" >&2; exit 2; }
}

world()
{
    WORLD_DIR=$( t_tmpdir ); export WORLD_DIR
    WORLD_SSH_ALIVE="bravo-mgmt.example.net charlie-mgmt.example.net"; export WORLD_SSH_ALIVE
    WORLD_RESTIC=ok; WORLD_ZFS_SNAP=ok; WORLD_DD=ok; WORLD_ZFS_CLONE=ok; WORLD_ZFS_PROPS=ok; WORLD_LEFTOVER=""; export WORLD_RESTIC WORLD_ZFS_SNAP WORLD_DD WORLD_ZFS_CLONE WORLD_ZFS_PROPS WORLD_LEFTOVER
    # The clone's device: the zfs shim creates it where backup_volume_read
    # looks, which is this directory rather than /dev/zvol (a seam, like the
    # sleep below).
    BACKUP_ZVOL_DIR="${WORLD_DIR}/zvol"; export BACKUP_ZVOL_DIR; mkdir -p "${BACKUP_ZVOL_DIR}"
    # The retry's wait is injected so the suite never sits in sleep(1), and it
    # RECORDS what it was asked to wait -- a backoff whose delays are thrown
    # away is only a claim. The attempt count and the base are left at the
    # shipped defaults so the tests measure what the product does rather than
    # numbers the test chose.
    BACKUP_STREAM_SLEEP_CMD="${SHIM}/recordsleep"; export BACKUP_STREAM_SLEEP_CMD
    SEANCE_STATE_DIR="${WORLD_DIR}/state"; SEANCE_RUN_DIR="${WORLD_DIR}/run"; export SEANCE_STATE_DIR SEANCE_RUN_DIR
    mkdir -p "${SEANCE_STATE_DIR}" "${SEANCE_RUN_DIR}"
    SEANCE_MOCK_LOG="${WORLD_DIR}/mock.log"; SEANCE_MOCK_SCRIPT="${WORLD_DIR}/mock.script"; export SEANCE_MOCK_LOG SEANCE_MOCK_SCRIPT
    : > "${SEANCE_MOCK_SCRIPT}"
    SEANCE_MOCK_NODE=alpha; SEANCE_MOCK_WORKDIR="${WORLD_DIR}/workdir"; export SEANCE_MOCK_NODE SEANCE_MOCK_WORKDIR
    mkdir -p "${SEANCE_MOCK_WORKDIR}/jails-system/web01" "${SEANCE_MOCK_WORKDIR}/jails-system/db01" "${SEANCE_MOCK_WORKDIR}/jails-system/arc01"
    SEANCE_BACKUP_METRICS="${WORLD_DIR}/metrics/seance-backup.prom"; export SEANCE_BACKUP_METRICS
    mkdir -p "${WORLD_DIR}/metrics"
}

# run_backup [--guest g] [--dry-run] [--prune] [--node-only] [--unlocked]
#
# backup_run in a subshell, holding the lock already (as the re-entered run
# does) unless --unlocked asks for the lockf path.
run_backup()
{
    local _g _dry _prune _node _locked
    _g=""; _dry=0; _prune=0; _node=0; _locked=1
    while [ $# -gt 0 ]; do
        case "$1" in
            --guest) shift; _g=$1 ;;
            --dry-run) _dry=1 ;;
            --prune) _prune=1 ;;
            --node-only) _node=1 ;;
            --unlocked) _locked=0 ;;
        esac
        shift
    done
    OUT=$( backup_run "${_g}" "${_dry}" "${_prune}" "${_node}" "${_locked}" 2> "${WORLD_DIR}/stderr" ); RC=$?
}

restic_calls() { grep -v '^stdin ' "${WORLD_DIR}/restic.log" 2>/dev/null; }

t_plan 134

# ---------------------------------------------------------------------------
# A plain run: the two running guests, arc01 stopped at home with peers alive
# and nobody running it, then the node step into the SAME repository.
# ---------------------------------------------------------------------------
write_conf; world
run_backup
t_is "${RC}" "0" "a clean run exits 0"
t_like "${OUT}" "^backup web01: ok \(running here\)" "web01 runs here and is sent"
t_like "${OUT}" "backup db01: ok \(running here\)" "db01 runs here and is sent"
t_like "${OUT}" "backup arc01: ok \(stopped at home, no living peer runs it\)" "arc01 is stopped at home and nobody else runs it: ours"
t_like "${OUT}" "backup node: ok" "the node step ran"
t_like "${OUT}" "backup: 3 ok, 0 failed, 0 skipped, node ok$" "and the summary counts"

t_is "$( grep -c 'placement --hosted' "${WORLD_DIR}/ssh.log" )" "2" "both living peers were asked what they host, once each"
MROOT="${CONF_DIR}/mnt"
t_is "$( restic_calls | grep -c ' backup ' )" "9" "nine uploads reached restic: three filesystem trees with their properties, one volume image, its properties, three registrations, the node step"
t_like "$( restic_calls )" "archives/site/cluster	-o sftp.command=ssh -i ${CONF_DIR}/key -o UserKnownHostsFile=${CONF_DIR}/kh backup@archive.example.net -s sftp backup ${MROOT}/web01/root ${MROOT}/web01/root.props --host seance --tag guest=web01 --tag node=alpha" \
    "a filesystem is backed up AS FILES from its read-only clone mounted at <mount root>/<guest>/root, with its properties beside it, labelled and tagged, over the configured sftp command"
t_like "$( restic_calls )" "backup ${MROOT}/db01/root ${MROOT}/db01/root.props --host seance --tag guest=db01" "a bhyve guest's root dataset the same way"
t_like "$( restic_calls )" "backup --stdin --stdin-filename db01/dsk1.vhd.img --host seance --tag guest=db01" "and its disk volume as raw BYTES on stdin, named <guest>/<tail>.img"
t_like "$( restic_calls )" "backup --stdin --stdin-filename db01/dsk1.vhd.props --host seance --tag guest=db01" "with the volume's properties as their own small upload"
t_is "$( grep -c '^stdin 4096 bytes' "${WORLD_DIR}/restic.log" )" "1" "the image's bytes are the clone device's bytes, every one of them"
t_like "$( cat "${WORLD_DIR}/dd.log" )" "^if=${WORLD_DIR}/zvol/pool0/seance-backup/db01__dsk1.vhd bs=1m$" "read by dd from the CLONE's device, never the live volume's"
t_unlike "$( cat "${WORLD_DIR}/restic.log" "${WORLD_DIR}/zfs.log" )" "(^|[ 	])-R([ 	]|$)" "no replication package anywhere: -R appears in neither restic's nor zfs's arguments"
t_unlike "$( cat "${WORLD_DIR}/zfs.log" )" "^send " "NO zfs send anywhere: a send stream carries the snapshot GUID in every record and deduplicates nothing (measured 2026-12-30)"
t_like "$( cat "${WORLD_DIR}/zfs.log" )" "^clone -o readonly=on -o volmode=dev pool0/db01/dsk1.vhd@seance-alpha-[0-9T]*Z pool0/seance-backup/db01__dsk1.vhd$" "the volume is cloned read-only as a bare device under the clone root"
t_like "$( cat "${WORLD_DIR}/zfs.log" )" "^clone -o readonly=on -o mountpoint=${MROOT}/web01/root pool0/web01@seance-alpha-[0-9T]*Z pool0/seance-backup/web01__root$" "a filesystem is cloned read-only and mounted at its stable path"
t_is "$( grep -c '^clone ' "${WORLD_DIR}/zfs.log" )" "4" "four clones, one per dataset"
t_is "$( grep -c '^destroy pool0/seance-backup/' "${WORLD_DIR}/zfs.log" )" "4" "and four destroys: every clone is gone before the run ends"
t_rc 1 "the volume clone's device is gone with it" -- test -e "${WORLD_DIR}/zvol/pool0/seance-backup/db01__dsk1.vhd"
t_rc 1 "and the properties files do not outlive the run" -- test -e "${MROOT}/db01/dsk1.vhd.props"
t_like "$( restic_calls )" "backup ${SEANCE_MOCK_WORKDIR}/jails-system/web01 --host seance --tag guest=web01" "the registration directory follows the stream"
t_like "$( restic_calls | tail -n 1 )" "^sftp:backup@archive.example.net:archives/site/cluster	.* backup ${CONF_DIR} ${SEANCE_MOCK_WORKDIR}/jails-system/web01 ${SEANCE_MOCK_WORKDIR}/jails-system/db01 ${SEANCE_MOCK_WORKDIR}/jails-system/arc01 ${SEANCE_STATE_DIR}/packages.txt --host alpha --tag node=alpha$" \
    "the node step carries the node paths that exist, every registration and the package list AT A STABLE PATH, to the guest repository when no node repository is set"
t_unlike "$( restic_calls | tail -n 1 )" "/seance\.[A-Za-z0-9]*/packages.txt" "the package list is not under the run's temporary directory: a path that changes every run makes every node snapshot its own group, which the keep policy keeps forever"
t_unlike "$( restic_calls )" "/nonexistent/path" "a node path that does not exist is left out"
t_like "$( cat "${WORLD_DIR}/stderr" )" "warning: backup node: /nonexistent/path does not exist here and is left out" "and the warning says so"
t_is "$( grep -c forget "${WORLD_DIR}/restic.log" )" "0" "no forget without --prune"
t_rc 1 "RESTIC_PASSWORD was never in restic's environment" -- test -s "${WORLD_DIR}/restic.err"
t_unlike "$( cat "${WORLD_DIR}/restic.log" )" "hunter2" "the password text is not on any restic argument"
t_is "$( sort -u "${WORLD_DIR}/restic.pwfile" )" "${PW}" "restic was handed the password FILE, every time"
t_like "$( cat "${WORLD_DIR}/zfs.log" )" "^snapshot -r pool0/web01@seance-alpha-[0-9]*T[0-9]*Z$" "the snapshot is recursive, in this node's lineage"
t_like "$( cat "${WORLD_DIR}/zfs.log" )" "^get -Hp -o property,value -s local,received all pool0/web01$" "the properties set on the dataset are read from the DATASET, not its snapshot (a filesystem snapshot carries no mountpoint)"
t_like "$( cat "${WORLD_DIR}/zfs.log" )" "^get -Hp -o property,value volsize,volblocksize,recordsize,compression pool0/db01/dsk1.vhd$" "and the four that shape the bytes whatever their source, since volblocksize has none"
t_is "$( grep -c '^stdin 55 bytes' "${WORLD_DIR}/restic.log" )" "1" "the volume's .props carries volsize, volblocksize and compression and not the filesystem-only line (55 bytes: volsize, volblocksize, compression)"
t_unlike "$( cat "${WORLD_DIR}/zfs.log" )" "^destroy .*@" "nothing here destroys a snapshot: the only destroys are of clones"

M="${SEANCE_BACKUP_METRICS}"
t_like "$( cat "${M}" )" "^seance_backup_last_run_timestamp_seconds [0-9]*$" "metrics: the run is stamped"
t_like "$( cat "${M}" )" 'seance_backup_last_rc[{]guest="web01"[}] 0' "metrics: a guest's rc"
t_like "$( cat "${M}" )" 'seance_backup_last_success_timestamp_seconds[{]guest="arc01"[}] [0-9]*' "metrics: a guest's last success"
t_like "$( cat "${M}" )" 'seance_backup_last_rc[{]guest="_node"[}] 0' "metrics: the node step as _node"

# A PARTIAL RUN MUST NOT NARROW THE MONITORING. Same world as the full run
# above, so the file it wrote is what a narrowed run now has to preserve.
# Measured 2026-12-23: a hand-run `backup --guest <g>` replaced a node's six
# rows with two, and because BackupStale tests the success stamp PER SERIES the
# four guests whose rows vanished stopped being watched instead of alerting.
run_backup --guest web01
t_like "$( cat "${M}" )" 'seance_backup_last_rc[{]guest="web01"[}] 0' \
    "a narrowed run records the guest it ran"
t_like "$( cat "${M}" )" 'seance_backup_last_rc[{]guest="db01"[}] 0' \
    "and carries forward a guest it did not attempt, so that guest stays WATCHED"
t_like "$( cat "${M}" )" 'seance_backup_last_success_timestamp_seconds[{]guest="arc01"[}] [0-9]*' \
    "including the success stamp BackupStale reads, not just the rc"
t_is "$( grep -c 'seance_backup_last_rc[{]guest=' "${M}" )" "4" \
    "so the node still publishes one row per guest plus _node, not only the one it ran"

# ...AND A FULL RUN STILL REPLACES IT WHOLESALE, which is what makes a destroyed
# guest's row stop being published rather than carried forward forever.
printf 'seance_backup_last_rc{guest="departed99"} 0\n' >> "${M}"
run_backup
t_unlike "$( cat "${M}" )" 'guest="departed99"' \
    "a full run replaces the file wholesale: it is the authority on which guests exist here"
t_like "$( cat "${M}" )" 'seance_backup_last_rc[{]guest="db01"[}] 0' \
    "and still carries every guest it did attempt"

# ---------------------------------------------------------------------------
# backup=no, and a stopped home guest a peer runs
# ---------------------------------------------------------------------------
write_conf "guest_db01_backup=no"; world
printf 'hosted\tarc01\t1\t0\n' > "${WORLD_DIR}/hosted.bravo"
run_backup
t_is "${RC}" "0" "skips are not failures"
t_like "${OUT}" "backup db01: skip \(backup=no in the configuration\)" "backup=no is honoured and said"
t_like "${OUT}" "backup arc01: skip \(hosted and running on bravo, which sends it\)" "a stopped home guest that bravo runs is bravo's to send"
t_like "${OUT}" "backup: 1 ok, 0 failed, 2 skipped, node ok$" "summary"
t_is "$( restic_calls | grep -c "backup ${MROOT}/" )" "1" "only web01's tree was sent"

# ---------------------------------------------------------------------------
# backup_exclude: ONE dataset off the off-site copy, the guest still backed up
#
# The case this exists for: a disk whose contents churn and rebuild themselves
# should stay in the guest's tree -- snapshotted, replicated, failing over with
# the guest -- and skip only the off-site stream. db01 is the two-dataset guest
# here, so excluding its disk leaves exactly one stream.
# ---------------------------------------------------------------------------
write_conf "guest_db01_backup_exclude=dsk1.vhd"; world
run_backup --guest db01
t_is "${RC}" "0" "a guest with an excluded dataset still succeeds"
t_like "${OUT}" "backup db01: ok" "and is ok, not skipped: the guest IS backed up"
t_like "$( restic_calls )" "backup ${MROOT}/db01/root " "its root still goes off-site"
t_unlike "$( restic_calls )" "stdin-filename db01/dsk1.vhd" "the excluded disk does not"
t_unlike "$( cat "${WORLD_DIR}/zfs.log" )" "^clone .*dsk1.vhd" "and is not even cloned"
t_like "$( cat "${WORLD_DIR}/stderr" )" "not sent off-site \(backup_exclude\)" \
    "and the run says which dataset it held back"
t_like "$( cat "${WORLD_DIR}/zfs.log" )" "^snapshot -r pool0/db01@seance-alpha-" \
    "THE SNAPSHOT IS STILL RECURSIVE: the excluded disk is still snapshotted, so repl and promote are untouched"

write_conf "guest_db01_backup_exclude=dsk1.vhd"; world
run_backup --guest db01 --dry-run
t_like "${OUT}" "would SKIP pool0/db01/dsk1.vhd \(backup_exclude\)" \
    "the dry run names what the exclusion takes out, so it can be confirmed before a night rides on it"
t_like "${OUT}" "would snapshot pool0/db01, clone it read-only and send it as db01/root \(bytes or files, by type\) with db01/root.props" "while the rest still would be sent"

# A DEAD EXEMPTION MUST NOT PASS AS A WORKING ONE. dsk9.vhd matches nothing;
# naively that silently sends the churn it was added to stop and still says ok.
write_conf "guest_db01_backup_exclude=dsk9.vhd"; world
run_backup --guest db01
t_is "${RC}" "0" "an exclusion that matches nothing does not fail the run"
t_like "$( cat "${WORLD_DIR}/stderr" )" "backup_exclude names dsk9.vhd, which is not a dataset of this guest" \
    "but it is said out loud, with the consequence named"
t_like "$( restic_calls )" "stdin-filename db01/dsk1.vhd.img" \
    "and the disk it failed to name is still sent, which is why the warning matters"
t_like "$( restic_calls | tail -n 1 )" "jails-system/db01 .*jails-system/arc01" "but the node step still carries every registration, skipped guests included"

# ---------------------------------------------------------------------------
# A silent peer: a stopped home guest cannot be decided
# ---------------------------------------------------------------------------
write_conf; world
WORLD_SSH_ALIVE="bravo-mgmt.example.net"; export WORLD_SSH_ALIVE
: > "${WORLD_DIR}/hosted.bravo"
# charlie is dead to the probe, so it is not asked and not silent. Make bravo
# answer the probe but fail the question instead.
cat > "${SHIM}/ssh" <<'EOF2'
set -u
prev=""; cur=""
for a in "$@"; do prev=${cur}; cur=$a; done
addr=${prev#*@}; cmd=${cur}
printf '%s %s\n' "${addr}" "${cmd}" >> "${WORLD_DIR}/ssh.log"
case " ${WORLD_SSH_ALIVE:-} " in *" ${addr} "*) ;; *) exit 255 ;; esac
case "${cmd}" in "exit 0") exit 0 ;; *) exit 1 ;; esac
EOF2
run_backup
t_is "${RC}" "1" "a guest that cannot be decided fails the run"
t_like "${OUT}" "backup arc01: FAIL \(stopped at home and bravo did not answer: cannot tell whether it runs there\)" "and names the peer"
t_like "${OUT}" "backup web01: ok" "the running guests still went"
t_is "$( restic_calls | grep -c 'arc01/' )" "0" "and no stale copy of arc01 was sent under its name"
t_like "$( cat "${SEANCE_BACKUP_METRICS}" )" 'seance_backup_last_rc[{]guest="arc01"[}] 1' "metrics record the failure"
t_unlike "$( cat "${SEANCE_BACKUP_METRICS}" )" 'last_success_timestamp_seconds[{]guest="arc01"[}]' "and no success time for it"
# restore the full ssh shim for what follows
cat > "${SHIM}/ssh" <<'EOF2'
set -u
prev=""; cur=""
for a in "$@"; do prev=${cur}; cur=$a; done
addr=${prev#*@}; cmd=${cur}
printf '%s %s\n' "${addr}" "${cmd}" >> "${WORLD_DIR}/ssh.log"
case " ${WORLD_SSH_ALIVE:-} " in *" ${addr} "*) ;; *) exit 255 ;; esac
case "${cmd}" in
    "exit 0") exit 0 ;;
    *"placement --hosted")
        peer=${addr%%-*}; f="${WORLD_DIR}/hosted.${peer}"; n=0
        if [ -f "${f}" ]; then cat "${f}"; n=$( wc -l < "${f}" | tr -d ' ' ); fi
        printf 'placement: hosted %s guest(s)\n' "${n}"; exit 0 ;;
    *) exit 1 ;;
esac
EOF2
chmod 0755 "${SHIM}/ssh"

# ---------------------------------------------------------------------------
# Hosted here for somebody else and running: ours. Stopped: in transit, theirs.
# ---------------------------------------------------------------------------
write_conf; world
printf 'web01\tbravo\narc01\tcharlie\n' > "${SEANCE_STATE_DIR}/placement"
run_backup
t_like "${OUT}" "backup web01: ok \(running here\)" "a guest hosted here for bravo and RUNNING here is ours: the live data is here"
t_like "${OUT}" "backup arc01: skip \(stopped here and hosted for charlie, which sends it\)" "a guest hosted here for charlie and stopped is in transit: charlie's"
t_is "$( { [ -f "${WORLD_DIR}/ssh.log" ] && grep -c 'placement --hosted' "${WORLD_DIR}/ssh.log"; } || echo 0 )" "0" "and with no stopped home guest nobody was asked anything"

# ---------------------------------------------------------------------------
# A standalone node: every guest its own, nobody asked
# ---------------------------------------------------------------------------
CONF="${CONF_DIR}/standalone.conf"
cat > "${CONF}" <<EOF2
cadence=900
standalone=yes
node_alpha_nodename=alpha
node_alpha_mgmt=alpha-mgmt.example.net
backup_repo=sftp:backup@archive.example.net:archives/one
backup_password_file=${PW}
backup_node_paths=${CONF_DIR}
backup_mount_root=${CONF_DIR}/mnt
EOF2
conf_load "${CONF}" || { echo "the standalone configuration did not load" >&2; exit 2; }
world
run_backup
t_is "${RC}" "0" "a standalone node's run exits 0"
t_like "${OUT}" "backup arc01: ok \(stopped at home, standalone node\)" "a stopped guest is its own: there is nobody else"
t_like "${OUT}" "backup: 3 ok, 0 failed, 0 skipped, node ok$" "all three guests sent"
t_rc 1 "and no ssh at all: no probe, no hosted question" -- test -e "${WORLD_DIR}/ssh.log"
t_is "$( restic_calls | grep -c "backup ${MROOT}/" )" "3" "three trees reached restic: every filesystem of the three guests"
t_is "$( restic_calls | grep -c 'stdin-filename db01/dsk1.vhd.img' )" "1" "and the one volume as an image"

# ---------------------------------------------------------------------------
# Dry run: says, asks nobody, sends nothing
# ---------------------------------------------------------------------------
write_conf; world
run_backup --dry-run
t_is "${RC}" "0" "a dry run exits 0"
t_like "${OUT}" "backup arc01: would send \(stopped at home \(peer check skipped: dry run\)\)" "a dry run says the peer check did not happen"
t_like "${OUT}" "would snapshot pool0/web01, clone it read-only and send it as web01/root \(bytes or files, by type\) with web01/root.props \(host seance, tags guest=web01 node=alpha\)" "and what it would send"
t_like "${OUT}" "would snapshot pool0/db01/dsk1.vhd, clone it read-only and send it as db01/dsk1.vhd \(bytes or files, by type\) with db01/dsk1.vhd.props" "every dataset, named as it will be stored"
t_unlike "$( cat "${WORLD_DIR}/zfs.log" 2>/dev/null )" "clone" "a dry run clones nothing"
t_like "${OUT}" "backup: dry run, 3 guest\(s\) would be sent, 0 skipped, 0 cannot be decided; nothing was sent, no peer was asked$" "the summary says so"
t_rc 1 "no ssh at all" -- test -e "${WORLD_DIR}/ssh.log"
t_rc 1 "no restic at all" -- test -e "${WORLD_DIR}/restic.log"
t_rc 1 "no zfs at all" -- test -e "${WORLD_DIR}/zfs.log"
t_rc 1 "and no metrics written for a run that did nothing" -- test -e "${SEANCE_BACKUP_METRICS}"

# ---------------------------------------------------------------------------
# A node repository of its own, --node-only, --prune on both
# ---------------------------------------------------------------------------
write_conf "backup_node_repo=sftp:backup@archive.example.net:archives/site/nodes" "backup_node_password_file=${NPW}"; world
run_backup --node-only --prune
t_is "${RC}" "0" "node-only with prune exits 0"
t_unlike "${OUT}" "backup web01" "node-only sends no guest"
t_like "$( restic_calls | grep ' backup ' )" "^sftp:backup@archive.example.net:archives/site/nodes	" "the node step went to the NODE repository"
t_is "$( grep -c "^${NPW}$" "${WORLD_DIR}/restic.pwfile" )" "$( grep -c 'archives/site/nodes' "${WORLD_DIR}/restic.log" )" "with the node password file, every time it was that repository"
t_like "$( restic_calls | grep 'archives/site/nodes' | grep forget )" "forget --group-by host,paths,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 3 --prune$" "--prune forgets on the node repository with the default keeps"
t_like "$( restic_calls | grep 'archives/site/cluster' | grep forget )" "forget --group-by host,paths,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 3 --prune$" "and on the guest repository"

write_conf "backup_keep_daily=14" "backup_keep_yearly=0"; world
run_backup --node-only --prune
t_is "$( restic_calls | grep -c forget )" "1" "one repository, one forget"
t_like "$( restic_calls | grep forget )" "keep-daily 14 --keep-weekly 4 --keep-monthly 12 --keep-yearly 0 --prune$" "with the configured keeps"

# ---------------------------------------------------------------------------
# Failures: restic, zfs send, the instant already taken, the lock
# ---------------------------------------------------------------------------
write_conf; world; WORLD_RESTIC=fail; export WORLD_RESTIC
run_backup --guest web01
t_is "${RC}" "1" "restic failing fails the run"
t_like "${OUT}" "backup web01: FAIL \(see the log\)" "and the guest line says FAIL"
t_like "$( cat "${WORLD_DIR}/stderr" )" "restic backup of web01/root failed \(rc 1\): Fatal: unable to open repository" "with the stream's name and restic's last line in the log"
t_is "$( restic_calls | grep -c "backup ${MROOT}/web01/root " )" "3" \
    "a persistent failure is attempted BACKUP_STREAM_ATTEMPTS times and then stops, rather than retrying forever"
t_is "$( grep -c '^destroy pool0/seance-backup/web01__root$' "${WORLD_DIR}/zfs.log" )" "1" "and the clone is destroyed on the failure path too"
t_like "$( cat "${WORLD_DIR}/stderr" )" "web01/root failed on every one of 3 attempts" \
    "and the log says the retries were exhausted, so an operator cannot read the last line as a lone transient"
t_is "$( tr '\n' ' ' < "${WORLD_DIR}/sleep.log" )" "60 120 " \
    "the wait DOUBLES between attempts -- the delays it actually asked for, not the ones it logged"

# A TRANSIENT MUST NOT COST THE NIGHT. Measured 2026-12-23: restic could not
# start the repository's sftp session for one guest, the four after it in the
# same run succeeded, nothing retried, and that guest had no new off-site copy
# for 24 hours. Fails the first upload only, then answers normally.
write_conf; world; WORLD_RESTIC=failonce; export WORLD_RESTIC
run_backup --guest web01
t_is "${RC}" "0" "a transient on the first upload no longer fails the run"
t_like "${OUT}" "backup web01: ok" "and the guest ends ok"
t_is "$( restic_calls | grep -c "backup ${MROOT}/web01/root " )" "2" \
    "the upload was attempted twice: the transient, then the retry that carried it"
t_is "$( grep -c '^clone ' "${WORLD_DIR}/zfs.log" )" "1" "on ONE clone: a retry re-reads the clone, it does not re-clone"
t_like "$( cat "${WORLD_DIR}/stderr" )" "attempt 1/3, retrying" \
    "with the attempt it retried named, so a retried night is distinguishable from a clean one"

write_conf; world; WORLD_DD=fail; export WORLD_DD
run_backup --guest db01
t_is "${RC}" "1" "a device read that fails behind a restic that succeeded is still a failure"
t_like "$( cat "${WORLD_DIR}/stderr" )" "reading pool0/db01/dsk1.vhd@seance-alpha-.* failed \(rc 1\); what restic stored as db01/dsk1.vhd.img is not the whole device" "and says why that matters"
t_unlike "$( restic_calls )" "stdin-filename db01/dsk1.vhd.props" "and the properties of an image that did not arrive are not sent as if it had"

write_conf; world; WORLD_RESTIC="failpath:${CONF_DIR}/mnt/db01/root "; export WORLD_RESTIC
run_backup --guest db01
t_is "${RC}" "1" "one failed dataset of a guest's tree fails the guest"
t_like "${OUT}" "backup db01: FAIL" "named"
t_like "$( restic_calls )" "stdin-filename db01/dsk1.vhd.img" "but the other dataset was still sent"
# The retry changes this count and the change is the point: only db01's ROOT
# upload is made to fail, so the failing dataset is attempted three times and
# the healthy one once. Counted per dataset rather than as a total, so a wrong
# distribution cannot satisfy the same sum.
t_is "$( restic_calls | grep -c "backup ${MROOT}/db01/root " )" "3" \
    "the failing dataset was attempted three times"
t_is "$( restic_calls | grep -c 'stdin-filename db01/dsk1.vhd.img' )" "1" \
    "and the healthy one exactly once -- a retry of one dataset does not resend its siblings"
t_like "$( cat "${SEANCE_BACKUP_METRICS}" )" 'seance_backup_last_rc[{]guest="db01"[}] 1' "and the metrics say which guest"

# A CLONE THAT WILL NOT BE MADE is a failed dataset, named, and nothing is
# read from the live dataset in its place.
write_conf; world; WORLD_ZFS_CLONE="fail:pool0/db01/dsk1.vhd@"; export WORLD_ZFS_CLONE
run_backup --guest db01
t_is "${RC}" "1" "a clone that fails fails the guest"
t_like "$( cat "${WORLD_DIR}/stderr" )" "zfs clone of pool0/db01/dsk1.vhd@seance-alpha-[0-9T]*Z failed" "named"
t_rc 1 "and dd was never run against anything" -- test -e "${WORLD_DIR}/dd.log"

# PROPERTIES THAT CANNOT BE READ stop the dataset before any bytes go: an
# image nobody can put back on a dataset is not a backup.
write_conf; world; WORLD_ZFS_PROPS=fail; export WORLD_ZFS_PROPS
run_backup --guest web01
t_is "${RC}" "1" "unreadable properties fail the guest"
t_like "$( cat "${WORLD_DIR}/stderr" )" "the properties of pool0/web01 could not be read; without them the bytes cannot be put back on a dataset" "and say why"
t_unlike "$( cat "${WORLD_DIR}/zfs.log" )" "^clone" "and nothing was cloned for it"

# A LEFTOVER CLONE from a killed run is swept first, out loud: it pins a
# snapshot the ladder wants gone and would collide with tonight's clone.
write_conf; world; WORLD_LEFTOVER="web01__root"; export WORLD_LEFTOVER
run_backup --guest web01
t_is "${RC}" "0" "a leftover clone does not fail tonight's run"
t_like "$( cat "${WORLD_DIR}/stderr" )" "warning: backup: pool0/seance-backup/web01__root was left behind by an earlier run; destroying it" "it is named as a finding about the last run"
t_like "$( head -n 4 "${WORLD_DIR}/zfs.log" )" "^destroy -r pool0/seance-backup/web01__root$" "and destroyed BEFORE anything is snapshotted or cloned"
write_conf; world
run_backup --guest web01
t_unlike "$( cat "${WORLD_DIR}/stderr" )" "left behind" "and a clean clone root says nothing"

write_conf; world; WORLD_ZFS_SNAP=exists; export WORLD_ZFS_SNAP
run_backup --guest web01
t_is "${RC}" "0" "an instant another tick already took is reused"
t_like "$( cat "${WORLD_DIR}/stderr" )" "already exists; another tick took this instant. Sending it." "and the log says so"

write_conf; world
mkdir -p "${SEANCE_RUN_DIR}/lock"
lockf -k -t 0 "${SEANCE_RUN_DIR}/lock/backup" sleep 4 &
HOLDER=$!
sleep 1
run_backup --guest web01 --unlocked
wait "${HOLDER}" 2>/dev/null
t_is "${RC}" "1" "a second run while one holds the lock exits 1"
t_is "${OUT}" "backup: another run holds the lock on this node; nothing done" "and says so, once"

write_conf; world
run_backup --guest nosuch
t_is "${RC}" "1" "naming a guest this node does not have is a failure"
t_like "${OUT}" "backup nosuch: FAIL \(this node has no such guest\)" "named as such"

t_done
