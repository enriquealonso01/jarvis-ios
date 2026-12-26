#!/bin/bash
# TEMPORARY diagnosis: what the runner is doing, and a stop for an app that eats its memory.
OUT="$PWD/qa-out/watch.log"
while true; do
  { date -u +%T; sysctl -n vm.loadavg vm.swapusage; memory_pressure -Q | tail -1; ps -axo rss=,pcpu=,pid=,comm= | sort -rn | head -8; } >> "$OUT" 2>&1
  ps -axo rss=,pid=,comm= | grep "HermesMobile.app/HermesMobile$" | while read -r RSS PID _; do
    if [ "$RSS" -gt 1800000 ]; then
      echo "!! app at $RSS KB: sampling and stopping it" >> "$OUT"
      perl -e 'alarm shift; exec @ARGV' 40 sample "$PID" 3 -file "$PWD/qa-out/app-sample-$(date +%s).txt" > /dev/null 2>&1
      kill -9 "$PID"
    fi
  done
  sleep 10
done
