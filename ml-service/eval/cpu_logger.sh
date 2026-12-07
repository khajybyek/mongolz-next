#!/usr/bin/env bash
# Background companion of run_latency_bench.sh: every 15 s, one line with the
# load averages and the %CPU of the benchmark's process tree ("mine") versus
# everything else on the machine ("others", plus the top three). The load
# average alone cannot tell the two apart: the benchmark's own thread pools
# (onnxruntime, OpenCV, x264) inflate it. ps %cpu is a decayed average.
#
#   ml-service/eval/cpu_logger.sh <log_path> [samples]
log="${1:?usage: $0 <log_path> [samples]}"; n="${2:-100000}"
for _ in $(seq 1 "$n"); do
  la="$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' || true)"
  [[ -z "$la" && -r /proc/loadavg ]] && la="$(cut -d' ' -f1-3 /proc/loadavg)"
  ps -Ao pid=,ppid=,pcpu=,command= | awk -v ts="$(date '+%Y-%m-%dT%H:%M:%S%z')" -v la="$la" '
    { pid=$1; ppid=$2; cpu=$3; $1=$2=$3=""; cmd=substr($0,4); P[pid]=ppid; C[pid]=cpu; M[pid]=cmd }
    END {
      for (p in M) if (M[p] ~ /latency_bench\.py/) root[p]=1
      for (p in M) {
        q=p; mine=0
        for (d=0; d<6 && q>1; d++) { if (q in root) { mine=1; break } q=P[q] }
        if (mine) m+=C[p]
        else {
          o+=C[p]
          if (C[p]>T1) { T3=T2; N3=N2; T2=T1; N2=N1; T1=C[p]; N1=M[p] }
          else if (C[p]>T2) { T3=T2; N3=N2; T2=C[p]; N2=M[p] }
          else if (C[p]>T3) { T3=C[p]; N3=M[p] }
        }
      }
      split(N1,a," "); split(N2,b," "); split(N3,c," ")
      n1=a[1]; sub(/.*\//,"",n1); n2=b[1]; sub(/.*\//,"",n2); n3=c[1]; sub(/.*\//,"",n3)
      printf "%s load= %s mine=%.0f%% others=%.0f%% top_others=%s:%.0f,%s:%.0f,%s:%.0f\n", ts, la, m, o, n1, T1, n2, T2, n3, T3
    }' >> "$log"
  sleep 15
done
