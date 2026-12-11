#!/bin/sh
# Unit tests of files/wait-for-database.sh (how long the migration Job waits for the database, and on what) and
# files/migration-step.sh (the bound on the migration Job's steps after the wait): sh tests/wait-for-database/run.sh
# (the Helm chart workflow runs them under BusyBox too, as the app image would).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
files="$here/../../files"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

fail() { echo "FAIL: $1"; if [ -s "$work/out" ]; then sed 's/^/  | /' "$work/out"; fi; failures=$((failures + 1)); }

# cures <expected: yes|no> <DB_OWN: own|-> <what the server said>: waiting_cures's verdict.
cures() {
  got=no
  if ( . "$files/wait-for-database.sh"; if [ "$2" = own ]; then DB_OWN=own; fi; waiting_cures "$3" ); then got=yes; fi
  if [ "$got" = "$1" ]; then echo "ok: cures $1 ($2): $(printf %s "$3" | head -c 70 | tr '\n' ' ')"; else : > "$work/out"; fail "waiting_cures ($2) \"$3\": $got, expected $1"; fi
}

# Still starting, or not reachable yet (its pod not scheduled, scaled to zero, network policies yet to admit this pod):
# waited for as long as WAIT_SECONDS allows.
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: Connection refused
	Is the server running on that host and accepting TCP/IP connections?'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: timeout expired'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: FATAL:  the database system is starting up'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: FATAL:  the database system is not yet accepting connections
DETAIL:  Consistent recovery state has not been yet reached.'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: FATAL:  the database system is shutting down'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: server closed the connection unexpectedly'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: No route to host'
# The app image is Alpine: psql (musl) words a host or network it can't reach differently from glibc. go-sqlcmd says
# "network is unreachable", or "context deadline exceeded" when its login timeout runs out.
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: Host is unreachable'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: Network unreachable'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: Host is down'
cures yes - "Sqlcmd: Error: unable to open tcp connection with host 'mssql:1433': dial tcp 10.0.0.1:1433: connect: network is unreachable"
cures yes - "Sqlcmd: Error: Microsoft ODBC Driver 18 for SQL Server : context deadline exceeded."
# A server with every connection slot taken frees them by itself.
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: FATAL:  sorry, too many clients already'
cures yes - 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute'
# SQL Server refuses logins while it upgrades its databases after an image update: a login failure waiting cures.
cures yes own "Msg 18401, Level 14, State 1, Server mssql, Line 1
Login failed for user 'sa'. Reason: Server is in script upgrade mode. Only administrator can connect at this time."
# Name lookups dropped (network policies yet to admit this pod) are only slow, wherever the server is.
cures yes - 'psql: error: could not translate host name "db.example.com" to address: Try again'
cures yes - 'psql: error: could not translate host name "db.example.com" to address: Temporary failure in name resolution'
cures yes - "Sqlcmd: Error: Microsoft ODBC Driver 18 for SQL Server : unable to open tcp connection with host 'db.example.com:1433': dial tcp: lookup db.example.com on 10.43.0.10:53: read udp 10.42.0.5:40000->10.43.0.10:53: i/o timeout."
cures yes - "Sqlcmd: Error: unable to open tcp connection with host 'mssql:1433': dial tcp 10.0.0.1:1433: connect: connection refused"
cures yes - "mssql: login error: read tcp 10.0.0.2:40000->10.0.0.1:1433: read: connection reset by peer"
cures yes - "Msg 922, Level 14, State 1, Server mssql, Line 1
Database 'Headhunter' is being recovered. Waiting until recovery is finished."
cures yes - "Msg 904, Level 16, State 1, Server mssql, Line 1
Database 7 cannot be autostarted during server shutdown or startup."
cures yes - "RECOVERING"
# A name that doesn't resolve: the chart's own server's name is the chart's, so it only means its Service isn't there
# yet; anyone else's is a mistyped database.host.
cures yes own 'psql: error: could not translate host name "headhunter-postgres" to address: Name does not resolve'
cures no - 'psql: error: could not translate host name "db.exmaple.com" to address: Name does not resolve'
cures no - 'psql: error: could not translate host name "db.exmaple.com" to address: Name or service not known'
cures no - "Sqlcmd: Error: unable to open tcp connection with host 'db.exmaple.com:1433': dial tcp: lookup db.exmaple.com on 10.43.0.10:53: no such host."
cures yes own "Sqlcmd: Error: unable to open tcp connection with host 'mssql:1433': dial tcp: lookup mssql on 10.43.0.10:53: no such host."
# Errors waiting doesn't cure: given ERROR_SECONDS, then the wait gives up saying why.
cures no own 'psql: error: connection to server at "headhunter-postgres" (10.0.0.1), port 5432 failed: FATAL:  password authentication failed for user "postgres"'
cures no - 'psql: error: connection to server at "db.example.com" (10.0.0.1), port 5432 failed: FATAL:  no pg_hba.conf entry for host "10.0.0.2", user "postgres", database "postgres", SSL encryption'
cures no - 'psql: error: connection to server at "db.example.com" (10.0.0.1), port 5432 failed: server certificate for "db" does not match host name "db.example.com"'
cures no - 'psql: error: connection to server at "db.example.com" (10.0.0.1), port 5432 failed: FATAL:  database "postgres" does not exist'
cures no own "Msg 18456, Level 14, State 1, Server mssql, Line 1
Login failed for user 'sa'."
cures no - "TLS Handshake failed: tls: failed to verify certificate: x509: certificate signed by unknown authority"
cures no own "SUSPECT"
cures no own "OFFLINE"
cures no own "RESTORING"
# Anything not listed (an error never seen) is given ERROR_SECONDS too: waiting on it all day helps no one.
cures no own 'psql: error: something new'
cures no own ""

# scenario <name> <expected status> <expected output pattern> <WAIT_SECONDS> <ERROR_SECONDS|-> <commands>: runs the
# commands after wait_begin, on a clock that only sleep moves (from 1000000, 25 times as fast: sleep 2 is 50 s), in a
# subshell; the commands loop until still_waiting gives up (or stop with "exit 0" themselves).
scenario() {
  name=$1 want=$2 pattern=$3
  rc=0
  (
    clock=1000000
    date() { echo "$clock"; }
    sleep() { clock=$((clock + $1 * 25)); }
    . "$files/wait-for-database.sh"
    WAIT_SECONDS=$4
    if [ "$5" != - ]; then ERROR_SECONDS=$5; fi
    wait_begin
    eval "$6"
  ) > "$work/out" 2>&1 || rc=$?
  if [ "$rc" != "$want" ]; then fail "$name: status $rc, expected $want"; return; fi
  if ! grep -q -- "$pattern" "$work/out"; then fail "$name: output lacks \"$pattern\""; return; fi
  echo "ok: $name"
}

refused='port 5432 failed: Connection refused'
scenario "unreachable: waits all of WAIT_SECONDS, then gives up saying why" 1 \
  "Giving up after 16m: PostgreSQL not ready: $refused" 1000 300 \
  'while :; do not_ready "PostgreSQL not ready: $refused" "$refused"; done'
scenario "unreachable: says why every 5 minutes" 1 \
  "Still waiting after 5m: PostgreSQL not ready: $refused" 1000 300 \
  'while :; do not_ready "PostgreSQL not ready: $refused" "$refused"; done'
# Someone watching the deploy sees at once what it is waiting for, then every 5 minutes.
scenario "unreachable: says why on the first failed try" 1 \
  "Still waiting after 0m: PostgreSQL not ready: $refused" 1000 300 \
  'while :; do not_ready "PostgreSQL not ready: $refused" "$refused"; done'
scenario "unreachable: says why once in the first 5 minutes, not on every try" 0 "lines: 1$" 1000 300 \
  'while [ "$(date)" -lt 1000250 ]; do not_ready "$refused" "$refused"; done > "$work/lines"; echo "lines: $(wc -l < "$work/lines" | tr -d " ")"'
scenario "a wrong password: says so once at first, not twice" 0 "lines: 1$" 84300 300 \
  'while [ "$(date)" -lt 1000250 ]; do not_ready "Login failed" "Login failed"; done > "$work/lines"; echo "lines: $(wc -l < "$work/lines" | tr -d " ")"'
scenario "unreachable: waits most of a day with the default budget" 1 \
  "Giving up after 1405m: " 84300 300 \
  'while :; do not_ready "$refused" "$refused"; done'
scenario "a wrong password: gives up after ERROR_SECONDS, not WAIT_SECONDS" 1 \
  "Giving up after 5m of an error waiting doesn't cure: password authentication failed" 84300 300 \
  'while :; do not_ready "password authentication failed" "password authentication failed"; done'
scenario "a wrong password: says at once that it won't wait long" 1 \
  "Not something waiting cures: giving it 5m. password authentication failed" 84300 300 \
  'while :; do not_ready "password authentication failed" "password authentication failed"; done'
# The clock for errors waiting doesn't cure starts again whenever the server is only starting in between.
scenario "an error that comes and goes while the server starts: waits on" 0 "ready at 1000600" 84300 300 \
  'while [ "$(date)" -lt 1000600 ]; do if [ $(( ($(date) - 1000000) / 200 % 2 )) = 0 ]; then not_ready "Login failed" "Login failed"; else not_ready starting "the database system is starting up"; fi; done; echo "ready at $(date)"'
scenario "a server that comes up: no giving up" 0 "up at 1003000" 84300 300 \
  'while [ "$(date)" -lt 1003000 ]; do not_ready "$refused" "$refused"; done; echo "up at $(date)"'
scenario "no ERROR_SECONDS (the app's wait): WAIT_SECONDS for either" 1 \
  "Giving up after 5m of an error waiting doesn't cure" 300 - \
  'while :; do not_ready "Login failed" "Login failed"; done'
scenario "no ERROR_SECONDS (the app's wait): WAIT_SECONDS for unreachable too" 1 \
  "Giving up after 5m: refused" 300 - \
  'while :; do not_ready refused "$refused"; done'
scenario "wait_hook runs every try and adds its note" 1 \
  "Still waiting after 5m: refused (hooked)" 400 - \
  'wait_hook() { wait_note=" (hooked)"; }; while :; do not_ready refused "$refused"; done'

# migration-step.sh: <name> <expected status> <expected output pattern> <deadline from now (- for no file)> <script>,
# in real time.
step() {
  name=$1 want=$2 pattern=$3
  rm -f "$work/deadline"
  if [ "$4" != - ]; then echo $(( $(date +%s) + $4 )) > "$work/deadline"; fi
  rc=0
  WORK_DEADLINE_FILE="$work/deadline" /bin/sh -c "$(cat "$files/migration-step.sh")" check-pending 2 "$5" > "$work/out" 2>&1 || rc=$?
  if [ "$rc" != "$want" ]; then fail "$name: status $rc, expected $want"; return; fi
  if ! grep -q -- "$pattern" "$work/out"; then fail "$name: output lacks \"$pattern\""; return; fi
  echo "ok: $name"
}
step "a step within its time: its output and status" 0 "migrated" 30 'echo migrated'
step "a step that fails: its own status, at once, no word about time" 3 "boom" 30 'echo boom; exit 3'
if grep -q "ran past" "$work/out"; then fail "a failing step blamed on time"; fi
start=$(date +%s)
step "a step that hangs: stopped at the deadline, saying so" 124 "Stopped check-pending: the migration's steps ran past migrations.workSeconds" 2 'sleep 30'
if [ $(( $(date +%s) - start )) -ge 10 ]; then fail "a hung step ran $(( $(date +%s) - start ))s past a 2s deadline"; fi
step "out of time before it starts: doesn't start" 1 "Out of time before check-pending" -5 'echo started'
if grep -q started "$work/out"; then fail "a step started after the deadline"; fi
# No deadline file (the wait didn't write one): migrations.workSeconds from now ($1, 2 s here).
step "no deadline file: workSeconds from now" 124 "ran past migrations.workSeconds (2s)" - 'sleep 30'
# A TERM to the step's PID 1 (the pod deleted) reaches the step's script, as it did when the script was PID 1.
rc=0
(
  echo $(( $(date +%s) + 30 )) > "$work/deadline"
  WORK_DEADLINE_FILE="$work/deadline" /bin/sh -c "$(cat "$files/migration-step.sh")" migrate 30 \
    'trap "echo got TERM; exit 7" TERM; while :; do sleep 1; done' > "$work/out" 2>&1 & pid=$!
  /bin/sleep 1; kill -TERM "$pid"; wait "$pid"
) || rc=$?
# The step's own status with BusyBox's timeout (the image's), which execs it; GNU timeout, a parent, may end with 143 instead.
if [ "$rc" != 0 ] && grep -q "got TERM" "$work/out"; then echo "ok: a TERM reaches the step"; else fail "a TERM to the wrapper: status $rc, the step's trap didn't run"; fi

if [ "$failures" -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo "All passed."
