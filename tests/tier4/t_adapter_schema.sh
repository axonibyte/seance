#!/bin/sh
# Tier 4 -- a guest's per-guest database against the platform's schema (#12).
#
# THE DEFECT: a sysdir that arrived from elsewhere carried a bhyvenic table
# without the two columns CBSD 15.1.2 added. compile_nic_args() SELECTs them
# by name, the SELECT failed, the loop saw no NIC, and bstart booted the guest
# with no network while printing "No such nic for VMs" as if that were a
# configuration. One guest, one day, no NIC.
#
# The core is pure: a sqlite file, a directory of the platform's own
# `local-<table>.schema` definitions (shell: one `column="type"` line per
# column), and the sqlcli to ask with. Here the file is real sqlite, the
# schema directory is written by the test, and sqlcli is sqlite3 wearing the
# platform's calling convention (<db> "<sql>").
#
# shellcheck disable=SC3043
set -u

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/harness.subr
. "$( dirname "$( realpath "$0" )" )/../lib/harness.subr"

# shellcheck source=../../lib/adapter.subr
# shellcheck source-path=SCRIPTDIR
. "${T_ROOT}/lib/adapter.subr"

command -v sqlite3 > /dev/null 2>&1 || { t_plan 1; t_skip "sqlite3 is not installed here"; t_done; }

DIR=$( t_tmpdir )
SQL="${DIR}/sqlcli"
cat > "${SQL}" <<'EOF2'
#!/bin/sh
exec sqlite3 -noheader "$1" "$2"
EOF2
chmod 0755 "${SQL}"

SCHEMA="${DIR}/share"; mkdir -p "${SCHEMA}"
# the platform's definition, as it ships: sourcing, comments, columns, extras
cat > "${SCHEMA}/local-bhyvenic.schema" <<'EOF2'
. ${distsharedir}/bhyvenic.conf

# Default SQL scheme for DB local::bhyvenic
#MYTABLE="bhyvenic"

jname="text default 0"
id="INTEGER PRIMARY KEY AUTOINCREMENT"
nic_order="integer default 0"
nic_driver="text default \"vtnet\""
nic_parent="text default \"auto\""		# upstream
nic_hwaddr="text default 0"			# MAC addr
nic_flags="text default \"0\""			# comma-separated flags
nic_vlan_untagged="text default \"0\""		# untagged VLAN ID
nic_vlan_tagged="text default \"0\""		# tagged VLAN set

CONSTRAINT=", FOREIGN KEY(jname) REFERENCES jails(jname)"

INITDB=""
EOF2
cat > "${SCHEMA}/local-bhyvedsk.schema" <<'EOF2'
jname="text default 0"
dsk_controller="text default \"ahci-hd\""
dsk_path="text default 0"
dsk_size="text default 0"
EOF2

# a pre-migration file: bhyvenic without the VLAN columns, bhyvedsk current,
# and a table the platform has no definition for
BEHIND="${DIR}/behind.sqlite"
sqlite3 "${BEHIND}" "CREATE TABLE bhyvenic (id INTEGER PRIMARY KEY AUTOINCREMENT, jname text, nic_order integer, nic_driver text, nic_parent text, nic_hwaddr text, nic_flags text);
CREATE TABLE bhyvedsk (jname text, dsk_controller text, dsk_path text, dsk_size text);
CREATE TABLE settings (astart integer, vm_ram integer);
INSERT INTO bhyvenic (jname, nic_driver, nic_parent, nic_hwaddr, nic_flags) VALUES ('vm01','vtnet','bridge0','00:a0:98:01:7c:1e','0');"
CURRENT="${DIR}/current.sqlite"
sqlite3 "${CURRENT}" "CREATE TABLE bhyvenic (id INTEGER PRIMARY KEY AUTOINCREMENT, jname text, nic_order integer, nic_driver text, nic_parent text, nic_hwaddr text, nic_flags text, nic_vlan_untagged text, nic_vlan_tagged text);
CREATE TABLE bhyvedsk (jname text, dsk_controller text, dsk_path text, dsk_size text);"

t_plan 11

OUT=$( _adapter_schema_missing "${BEHIND}" "${SCHEMA}" "${SQL}" ); RC=$?
t_is "${RC}" "1" "a file behind the schema is rc 1"
t_is "${OUT}" "bhyvenic.nic_vlan_untagged
bhyvenic.nic_vlan_tagged" "and names exactly the missing columns, table-qualified, in the schema's order"
t_unlike "${OUT}" "CONSTRAINT|INITDB|MYTABLE|distsharedir" \
    "the schema file's non-column lines are not read as columns"
t_unlike "${OUT}" "settings" "a table the platform has no definition for is not judged"

OUT=$( _adapter_schema_missing "${CURRENT}" "${SCHEMA}" "${SQL}" ); RC=$?
t_is "${RC}" "0" "a current file is rc 0"
t_is "${OUT}" "" "and prints nothing"

t_rc 2 "no such file is rc 2 (cannot tell), not 'current'" -- _adapter_schema_missing "${DIR}/none.sqlite" "${SCHEMA}" "${SQL}"
t_rc 2 "no schema directory is rc 2" -- _adapter_schema_missing "${BEHIND}" "${DIR}/noshare" "${SQL}"
t_rc 2 "no sqlcli is rc 2" -- _adapter_schema_missing "${BEHIND}" "${SCHEMA}" "${DIR}/nosql"

# the platform's own migration, as the pre-patch scripts write it, makes the
# behind file current: proof that the check and the remedy agree on "current"
sqlite3 "${BEHIND}" "ALTER TABLE bhyvenic ADD COLUMN nic_vlan_untagged TEXT DEFAULT '0'; ALTER TABLE bhyvenic ADD COLUMN nic_vlan_tagged TEXT DEFAULT '0';"
t_rc 0 "after the platform's ALTER TABLEs the same file is current" -- _adapter_schema_missing "${BEHIND}" "${SCHEMA}" "${SQL}"
t_is "$( sqlite3 -noheader "${BEHIND}" "SELECT nic_parent FROM bhyvenic" )" "bridge0" "and the row that was there is intact"

t_done
