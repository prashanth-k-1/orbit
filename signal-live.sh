#!/bin/bash
# Live phone signal on the Mac while you walk around with the phone. Ctrl-C to stop.
# Asks Orbit for a fresh reading every ~2 s and pings Google once.
LOG="$(dirname "$0")/logs/orbit.log"
best=-999; bestAt=""
printf "\n  Move the phone slowly. Hold each spot ~10 s.  (Ctrl-C to stop)\n\n"
printf "  %-8s %-8s %-5s %-24s %-10s %s\n" TIME dBm NET SIGNAL PING RATING
while true; do
  open -g "orbitmac://status"
  sleep 1.5
  line=$(grep "status: " "$LOG" | tail -1)
  dbm=$(echo "$line" | sed -n 's/.*(\(-[0-9]*\) dBm).*/\1/p')
  net=$(echo "$line" | sed -n 's/.*dBm) \([^ ]*\) data.*/\1/p')
  p=$(ping -c 1 -t 2 8.8.8.8 2>/dev/null | sed -n 's/.*time=\([0-9.]*\).*/\1/p')
  [ -z "$p" ] && p="timeout" || p="${p%.*} ms"
  if [ -z "$dbm" ]; then printf "  %-8s waiting for the phone (is Orbit connected?)\n" "$(date +%T)"; sleep 1; continue; fi
  # bar: -125 dBm = empty, -75 dBm = full
  n=$(( (dbm + 125) / 2 )); [ $n -lt 0 ] && n=0; [ $n -gt 24 ] && n=24
  bar=$(printf '%*s' $n '' | tr ' ' '#')
  if   [ $dbm -ge -90 ];  then r="GOOD"
  elif [ $dbm -ge -100 ]; then r="ok"
  elif [ $dbm -ge -110 ]; then r="weak"
  else r="very weak"; fi
  if [ $dbm -gt $best ]; then best=$dbm; bestAt=$(date +%T); r="$r  <- best so far"; fi
  printf "  %-8s %-8s %-5s %-24s %-10s %s\n" "$(date +%T)" "$dbm" "$net" "$bar" "$p" "$r"
  sleep 0.5
done
