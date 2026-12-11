# The database wait's functions (headhunter.waitForDatabaseScript: the migration Job's and the app's), which the
# chart inlines with these comments left out. Tests: tests/wait-for-database/run.sh.
#
# Two clocks. WAIT_SECONDS: how long it waits at most while the server is only unreachable or still starting (its pod
# not scheduled yet, or scaled to zero, say). ERROR_SECONDS (WAIT_SECONDS if unset): how long an error waiting can't
# cure may last in a row (a wrong password, a certificate refused, a damaged database, a mistyped external host, or an
# error not known here) before it gives up, saying why. Either way it ends by itself, before the Job's deadline, with
# a reason in its log. Every 5 minutes of waiting it says what it is waiting for.
#
# DB_OWN=own: DB_HOST is the chart's own server, whose name is the chart's, so its not resolving only means its Service
# isn't there yet. wait_hook runs on every try (onDemand: the template's Sablier poke) and may set wait_note, added to
# that line.

# waiting_cures <what the server said>: true when waiting can cure it - the server not reachable yet, or still
# starting or recovering. Errors waiting can't cure are checked first: a connection error's text may hold both.
waiting_cures() {
  if printf '%s\n' "$1" | grep -qiE 'login failed|password authentication failed|pg_hba\.conf|certificate|x509|does not exist|SUSPECT|EMERGENCY|RECOVERY_PENDING'; then
    return 1
  fi
  if printf '%s\n' "$1" | grep -qiE 'Name does not resolve|Name or service not known|no such host|bad address'; then
    [ "${DB_OWN:-}" = own ]
    return
  fi
  printf '%s\n' "$1" | grep -qiE 'Msg (904|922|952|983),|^RECOVERING$|starting up|shutting down|in recovery mode|not yet accepting connections|connection refused|connection reset|server closed the connection|broken pipe|EOF|i/o timeout|timed out|timeout expired|no route to host|Try again|Temporary failure in name resolution'
}

wait_hook() { :; }

# wait_begin: starts both clocks.
wait_begin() {
  wait_start=$(date +%s)
  wait_end=$(( wait_start + WAIT_SECONDS ))
  next_log=$(( wait_start + 300 ))
  lasting_since=""
  wait_note=""
}

# still_waiting <why> [lasting]: gives up saying why once its clock has run out (lasting: ERROR_SECONDS in a row,
# else WAIT_SECONDS in all); otherwise sleeps, saying why every 5 minutes.
still_waiting() {
  now=$(date +%s)
  if [ "${2:-}" = lasting ]; then
    if [ -z "$lasting_since" ]; then
      lasting_since=$now
      echo "Not something waiting cures: giving it $(( ${ERROR_SECONDS:-$WAIT_SECONDS} / 60 ))m. $1"
    fi
    if [ $(( now - lasting_since )) -ge "${ERROR_SECONDS:-$WAIT_SECONDS}" ]; then
      echo "Giving up after $(( (now - lasting_since) / 60 ))m of an error waiting doesn't cure: $1"
      exit 1
    fi
  else
    lasting_since=""
  fi
  if [ "$now" -ge "$wait_end" ]; then
    echo "Giving up after $(( (now - wait_start) / 60 ))m: $1"
    exit 1
  fi
  wait_hook
  if [ "$now" -ge "$next_log" ]; then
    echo "Still waiting after $(( (now - wait_start) / 60 ))m: $1$wait_note"
    next_log=$(( now + 300 ))
  fi
  sleep 2
}

# not_ready <why> <what the server said>: still_waiting, lasting unless waiting_cures what it said.
not_ready() {
  if waiting_cures "$2"; then still_waiting "$1"; else still_waiting "$1" lasting; fi
}
