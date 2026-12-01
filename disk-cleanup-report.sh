#!/usr/bin/env bash
# disk-cleanup-report.sh  (run ON THE PROXY server)
# Connects to each server with "cng <IP>", runs disk-cleanup.sh, and prints a
# before/after disk usage table (also saved as CSV in the current directory).
#
# Usage (curl):
#   curl -fsSL https://raw.githubusercontent.com/jahanzaibakhan/opsgenie/main/disk-cleanup-report.sh | bash -s -- servers.txt
#   curl -fsSL https://raw.githubusercontent.com/jahanzaibakhan/opsgenie/main/disk-cleanup-report.sh | bash -s -- 1.2.3.4 5.6.7.8
#   (no arguments = uses ./servers.txt)
#
# Optional env vars (put before "bash"):  PARALLEL=5  MOUNT=/  CONNECT_CMD=cng  CONNECT_TIMEOUT=15
#                                         CLEANUP_ARGS="--clear-app-cache --clear-plugin-backups"
#
# CLEANUP_ARGS: options passed to disk-cleanup.sh on every server (default: none,
# the normal cleanup). Allowed: --clear-app-cache, --clear-plugin-backups, --full-scan
#   --clear-app-cache       also clear WordPress/Magento/Laravel caches over 100 MiB
#                           (old plugin backups are only listed, never deleted)
#   --clear-plugin-backups  also delete old WordPress backup-plugin archives
#                           (the newest backup set in each plugin folder is kept)
#   e.g.  curl -fsSL <url> | CLEANUP_ARGS="--clear-app-cache" PARALLEL=5 bash -s -- servers.txt
#   e.g.  curl -fsSL <url> | PARALLEL=10 bash -s -- servers.txt
#
# CONNECT_TIMEOUT (seconds, default 15): if a server has not answered within this
# time it is abandoned and listed as TIMEOUT at the end of the report. It only
# limits the connection; a cleanup that is already running is never cut short.

# Everything is inside main() so bash reads the whole script before running it
# (required for safe "curl | bash" execution).
main() {
  set -uo pipefail

  local MOUNT="${MOUNT:-/}"
  local PARALLEL="${PARALLEL:-5}"
  CONNECT_CMD="${CONNECT_CMD:-cng}"
  CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"
  local CLEANUP_ARGS="${CLEANUP_ARGS:-}" arg
  # Only known options: the value is pasted into the command sent to each server.
  for arg in $CLEANUP_ARGS; do
    case "$arg" in
      --clear-app-cache|--clear-plugin-backups|--full-scan) ;;
      *) echo "ERROR: CLEANUP_ARGS: unknown option '$arg'. Allowed: --clear-app-cache --clear-plugin-backups --full-scan" >&2
         return 1 ;;
    esac
  done
  CLEANUP_ARGS=$(echo $CLEANUP_ARGS)   # normalise spacing
  local CLEANUP_URL="https://raw.githubusercontent.com/jahanzaibakhan/opsgenie/main/disk-cleanup.sh"

  # cng is usually an alias/function in ~/.bashrc, which only loads in
  # interactive shells. "curl | bash" is not interactive, so ask an
  # interactive bash for the definition and import it here.
  local name="${CONNECT_CMD%% *}" kind
  if ! type "$name" >/dev/null 2>&1; then
    kind=$(bash -ic "type -t $name" </dev/null 2>/dev/null | tail -1)
    case "$kind" in
      alias)
        shopt -s expand_aliases
        eval "$(bash -ic "alias $name" </dev/null 2>/dev/null | grep "^alias $name=" | tail -1)" ;;
      function)
        eval "$(bash -ic "declare -f $name" </dev/null 2>/dev/null | sed -n "/^$name ()/,\$p")" ;;
      file)
        CONNECT_CMD="$(bash -ic "type -P $name" </dev/null 2>/dev/null | tail -1)${CONNECT_CMD#"$name"}" ;;
    esac
  fi
  if ! type "${CONNECT_CMD%% *}" >/dev/null 2>&1; then
    echo "ERROR: '$name' not found. Run 'type $name' on this server and share the output." >&2
    return 1
  fi
  echo "Using: $(type "${CONNECT_CMD%% *}" 2>/dev/null | head -1)" >&2

  # ---- Server list ----------------------------------------------------------
  [ $# -eq 0 ] && set -- servers.txt
  SERVERS=()
  if [ $# -eq 1 ] && [ -f "$1" ]; then
    local line
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%#*}"; line="$(echo "$line" | xargs)"
      [ -n "$line" ] && SERVERS+=("$line")
    done < "$1"
  elif [ $# -eq 1 ] && [ "$1" = "servers.txt" ]; then
    echo "ERROR: servers.txt not found in $(pwd). Create it (one IP per line) or pass IPs as arguments." >&2
    return 1
  else
    SERVERS=("$@")
  fi
  [ ${#SERVERS[@]} -eq 0 ] && { echo "No servers found." >&2; return 1; }

  # ---- Commands sent to each server -----------------------------------------
  REMOTE_SCRIPT="{
M='$MOUNT'; URL='$CLEANUP_URL'; ARGS='$CLEANUP_ARGS'
$(cat <<'EOF'
  (set -o pipefail) 2>/dev/null && set -o pipefail
  usage() { df -Pk "$M" | awk 'NR==2 {print $2, $3, $4, $5}'; }   # size_kb used_kb avail_kb use%
  inodes_free() { df -Pi "$M" 2>/dev/null | awk 'NR==2 {print $4}'; }
  SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo -n"
  echo "BEFORE $(usage)"
  # /tmp may be unwritable (0 free inodes, full disk, or a root-owned old log).
  # Fall back to /dev/shm (RAM, uses no disk inodes), then /dev/null, so the
  # cleanup still runs instead of bash failing the redirect with rc=1.
  LOG=/tmp/disk-cleanup.log
  for L in /tmp/disk-cleanup.log /dev/shm/disk-cleanup.log /dev/null; do
    if { : >> "$L"; } 2>/dev/null; then LOG="$L"; break; fi
  done
  echo "LOG $LOG"
  curl -fsSL "$URL" | $SUDO bash -s -- $ARGS > "$LOG" 2>&1
  echo "RC $?"
  echo "AFTER $(usage) $(inodes_free)"
  exit 0
EOF
)
}"

  # ---- Run in parallel ------------------------------------------------------
  TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
  echo "Running cleanup on ${#SERVERS[@]} server(s), $PARALLEL at a time (connect timeout ${CONNECT_TIMEOUT}s)..." >&2
  echo "Cleanup mode: ${CLEANUP_ARGS:-normal (no options)}" >&2
  local i=0 ip
  for ip in "${SERVERS[@]}"; do
    i=$((i + 1))
    run_host "$ip" "$TMP/$(printf '%05d' "$i")" &
    while [ "$(jobs -rp | wc -l)" -ge "$PARALLEL" ]; do sleep 1; done
  done
  wait
  echo >&2

  print_report
}

# Kill a process and all of its descendants (ssh may be a grandchild of cng).
kill_tree() {
  local pid="$1" child
  for child in $(pgrep -P "$pid" 2>/dev/null); do kill_tree "$child"; done
  kill "$pid" 2>/dev/null
}

run_host() {
  local ip="$1" out="$2" raw="$2.raw" pid waited=0 timed_out=0
  # eval so aliases/functions like "cng" work
  ( eval "$CONNECT_CMD \"\$ip\"" <<< "$REMOTE_SCRIPT" > "$raw" 2>/dev/null ) &
  pid=$!

  # Connected = the remote has printed its BEFORE line. Give up after CONNECT_TIMEOUT.
  while kill -0 "$pid" 2>/dev/null && ! grep -q '^BEFORE' "$raw" 2>/dev/null; do
    if [ "$waited" -ge "$CONNECT_TIMEOUT" ]; then
      timed_out=1; kill_tree "$pid"; break
    fi
    sleep 1; waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null

  tr -d '\r' < "$raw" | awk -v ip="$ip" -v to="$timed_out" -v secs="$CONNECT_TIMEOUT" '
    /^BEFORE/ {size=$2; ub=$3; ab=$4; pb=$5}
    /^RC/     {crc=$2}
    /^AFTER/  {ua=$3; aa=$4; pa=$5; fi=$6}
    END {
      if (to == 1)           status = "TIMEOUT (" secs "s)"
      else if (ub == "")     status = "CONNECT FAILED"
      else if (crc == "")    status = "DISCONNECTED"
      else if (crc != 0)     status = "SCRIPT ERROR (rc=" crc ")"
      else                   status = "OK"
      print ip "|" size "|" ub "|" ab "|" pb "|" ua "|" aa "|" pa "|" status "|" fi
    }' > "$out"
  rm -f "$raw"
  echo "  done: $ip  ($(cut -d'|' -f9 "$out"))" >&2
}

print_report() {
  local REPORT="disk-cleanup-$(date +%Y%m%d-%H%M%S).csv"
  # OK servers first, then errors, then timeouts/connect failures at the very end.
  cat "$TMP"/[0-9]* | awk -F'|' '{
      r = ($9 == "OK") ? 0 : ($9 ~ /^(TIMEOUT|CONNECT FAILED)/) ? 2 : 1
      print r "|" $0 }' | sort -t'|' -k1,1n -s | cut -d'|' -f2- |
  awk -F'|' -v csv="$REPORT" -v secs="$CONNECT_TIMEOUT" '
    function h(kb,   s, u, i) {
      if (kb == "") return "-"
      s = ""; if (kb < 0) { s = "-"; kb = -kb }
      split("K M G T", u, " "); i = 1
      while (kb >= 1024 && i < 4) { kb /= 1024; i++ }
      return s sprintf("%.1f%s", kb, u[i])
    }
    function d(v) { return v == "" ? "-" : v }
    function n(c,   u, i) {           # inode count: 4823112 -> 4.8M
      if (c == "" || c !~ /^[0-9]+$/) return "-"
      split(" K M B", u, " "); i = 0
      while (c >= 1000 && i < 3) { c /= 1000; i++ }
      return i == 0 ? c : sprintf("%.1f%s", c, u[i])
    }
    BEGIN {
      fmt = "| %-16s | %-11s | %-8s | %-10s | %-11s | %-11s | %-8s | %-9s | %-22s |\n"
      sep = "+------------------+-------------+----------+------------+-------------+-------------+----------+-----------+------------------------+"
      print sep
      printf fmt, "Server IP", "Used Before", "Use% Bef", "Used After", "Free Inodes", "Avail After", "Use% Aft", "Freed", "Status"
      print sep
      print "server_ip,used_before_kb,use_pct_before,used_after_kb,free_inodes,avail_after_kb,use_pct_after,freed_kb,status" > csv
    }
    {
      freed = ($3 != "" && $6 != "") ? $3 - $6 : ""
      if (freed != "") total += freed
      if ($9 == "OK") ok++
      else if ($9 ~ /^TIMEOUT/) { tmo++; tlist = tlist "  " $1 "\n" }
      else { bad++; flist = flist "  " $1 "  (" $9 ")\n" }
      printf fmt, $1, h($3), d($5), h($6), n($10), h($7), d($8), h(freed), $9
      print $1 "," $3 "," $5 "," $6 "," $10 "," $7 "," $8 "," freed "," $9 > csv
    }
    END {
      print sep
      printf "Servers OK: %d   Failed: %d   Timed out: %d   Total freed: %s   CSV: %s\n", ok, bad, tmo, h(total + 0), csv
      if (flist != "") printf "\nFailed (check manually):\n%s", flist
      if (tlist != "") printf "\nTimed out, no answer within %ss (check manually):\n%s", secs, tlist
    }'
}

main "$@"
