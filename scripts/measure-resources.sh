#!/usr/bin/env bash
usage() {
  cat <<'EOF'
Read-only snapshot of the resources the Aam Digital instances on this server use, as TSV on
stdout: per container its peak and current memory and its mean CPU cores since start, with the
instance's COMPOSE_PROFILES and (for aam-backend-service) its JVM memory flags; per instance the
size of its CouchDB, SQS and backend data folders; and the server's own size and usage.
Self-contained: meant to be piped to a server, no checkout needed there.

Usage (from your machine, once per server; root reads the cgroup files and CouchDB data):
  ssh <server> 'sudo bash -s' < scripts/measure-resources.sh > <server>.tsv

Environment:
  SAMPLES=N INTERVAL=S   also sample `docker stats` N times, S seconds apart (default 30), and
                         report the highest CPU % and memory seen, which catches bursts that
                         the since-start averages smooth out:
                         ssh <server> 'sudo SAMPLES=20 bash -s' < scripts/measure-resources.sh

Next step: summarize the collected files (per service, per profile):
  python3 -I scripts/summarize-resources.py *.tsv

Writes nothing and prints no secrets. The .tsv files name instances and servers: keep them out
of the repository and public places. The summary names no instances.
EOF
  exit "${1:-1}"
}
# self-contained (no lib/init.sh: it runs on servers without a checkout), so it handles --help itself
case "${1:-}" in -h | --help) usage 0 ;; "") ;; *) usage ;; esac

set -uo pipefail
export LC_ALL=C
host=$(hostname)
now=$(date +%s)

# --- host line ---------------------------------------------------------------------------------
read -r mem_total mem_used mem_avail < <(free -m | awk '/Mem:/{print $2, $3, $7}')
disk=$(df -BG --output=size,used,avail / | tail -1 | tr -s ' ' | sed 's/^ //' | tr ' ' '/')
printf 'HOST\t%s\tnproc=%s\tmem_total_mb=%s\tmem_used_mb=%s\tmem_avail_mb=%s\tdisk_size_used_avail=%s\tload=%s\n' \
  "$host" "$(nproc)" "$mem_total" "$mem_used" "$mem_avail" "$disk" "$(cut -d' ' -f1-3 /proc/loadavg)"

# --- cgroup helpers (v2 systemd / v2 cgroupfs / v1) ----------------------------------------------
cg_dir() {
  local id=$1 d
  for d in /sys/fs/cgroup/system.slice/docker-"$id".scope /sys/fs/cgroup/docker/"$id"; do
    [[ -d $d ]] && { echo "$d"; return; }
  done
}
mem_mb() { # $1=id -> "current peak" in MB ("-" if unknown)
  local d cur peak
  d=$(cg_dir "$1")
  if [[ -n $d && -r $d/memory.current ]]; then
    cur=$(<"$d/memory.current")
    peak=$( [[ -r $d/memory.peak ]] && cat "$d/memory.peak" || echo "")
  elif [[ -r /sys/fs/cgroup/memory/docker/$1/memory.usage_in_bytes ]]; then
    cur=$(<"/sys/fs/cgroup/memory/docker/$1/memory.usage_in_bytes")
    peak=$(<"/sys/fs/cgroup/memory/docker/$1/memory.max_usage_in_bytes")
  fi
  awk -v c="${cur:-}" -v p="${peak:-}" 'BEGIN{
    printf "%s\t%s", (c==""?"-":sprintf("%.0f",c/1048576)), (p==""?"-":sprintf("%.0f",p/1048576)) }'
}
cpu_sec() { # $1=id -> total CPU seconds used since start
  local d
  d=$(cg_dir "$1")
  if [[ -n $d && -r $d/cpu.stat ]]; then
    awk '/^usage_usec/{printf "%.1f", $2/1e6}' "$d/cpu.stat"
  elif [[ -r /sys/fs/cgroup/cpuacct/docker/$1/cpuacct.usage ]]; then
    awk '{printf "%.1f", $1/1e9}' "/sys/fs/cgroup/cpuacct/docker/$1/cpuacct.usage"
  else echo "-"; fi
}
dir_mb() { [[ -d $1 ]] && nice -n 19 du -sm "$1" 2>/dev/null | cut -f1 || echo "-"; }

# --- per container -------------------------------------------------------------------------------
printf 'C\thost\tproject\tprofile\tservice\tuptime_h\tcpu_avg_cores\tmem_cur_mb\tmem_peak_mb\tmem_limit_mb\tjvm_mem_flags\n'
declare -A seen_proj
ids=$(docker ps -q --no-trunc) || { echo "docker ps failed" >&2; exit 1; }
for id in $ids; do
  # "|", not a tab: read collapses consecutive tabs, so a standalone container's empty labels would shift the fields
  info=$(docker inspect --format \
    '{{.Name}}|{{.State.StartedAt}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{.HostConfig.Memory}}' "$id") \
    || continue # removed since docker ps
  IFS='|' read -r name started project service wdir memlimit <<<"$info"
  [[ -z $project ]] && project="(none)" && service=${name#/}
  up=$(( now - $(date -d "$started" +%s) ))
  cs=$(cpu_sec "$id")
  cpu_avg=$(awk -v c="$cs" -v u="$up" 'BEGIN{ if (c=="-"||u<=0) print "-"; else printf "%.3f", c/u }')
  profile="-"
  [[ -n $wdir && -r $wdir/.env ]] && profile=$(grep -E '^COMPOSE_PROFILES=' "$wdir/.env" | tail -1 | cut -d= -f2- | tr -d '"'"'" )
  [[ -z $profile ]] && profile="database-only(default)"
  jvm="-"
  if [[ $service == aam-backend-service ]]; then
    jvm=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$id" \
      | grep -oE -- '-X(mx|ms)[0-9]+[kKmMgG]?|-XX:(Max|Initial|Min)RAMPercentage=[0-9.]+' | tr '\n' ' ')
    [[ -z $jvm ]] && jvm="(none: JVM default = 25% of host/limit RAM)"
  fi
  printf 'C\t%s\t%s\t%s\t%s\t%.1f\t%s\t%s\t%s\t%s\n' "$host" "$project" "$profile" "$service" \
    "$(awk -v u="$up" 'BEGIN{print u/3600}')" "$cpu_avg" "$(mem_mb "$id")" \
    "$( [[ $memlimit == 0 ]] && echo - || echo $((memlimit/1048576)) )" "$jvm"
  [[ -n $wdir ]] && seen_proj[$project]=$wdir
done

# --- per instance data size ----------------------------------------------------------------------
printf 'D\thost\tproject\tcouchdb_data_mb\tsqs_mb\tbackend_storage_mb\n'
for p in "${!seen_proj[@]}"; do
  w=${seen_proj[$p]}
  [[ -d $w/couchdb/data ]] || continue
  printf 'D\t%s\t%s\t%s\t%s\t%s\n' "$host" "$p" "$(dir_mb "$w/couchdb/data")" \
    "$(dir_mb "$w/storage/sqs")" "$(dir_mb "$w/storage/aam-backend-service")"
done

# --- optional burst sampling ---------------------------------------------------------------------
if [[ ${SAMPLES:-0} -gt 0 ]]; then
  printf 'S\thost\tcontainer\tmax_cpu_pct\tmax_mem_mb\n'
  for ((i = 0; i < SAMPLES; i++)); do
    docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}'
    if ((i < SAMPLES - 1)); then sleep "${INTERVAL:-30}"; fi
  done | awk -F'\t' -v h="$host" '
    function mb(s,  v){ v=s+0; if (s~/GiB/) v*=1024; else if (s~/KiB/) v/=1024; else if (s~/B$/ && s!~/[KMG]iB/) v/=1048576; return v }
    { c=$2; sub(/%/,"",c); split($3,m," / "); mm=mb(m[1])
      if (c+0>cpu[$1]) cpu[$1]=c+0; if (mm>mem[$1]) mem[$1]=mm }
    END{ for (k in cpu) printf "S\t%s\t%s\t%.1f\t%.0f\n", h, k, cpu[k], mem[k] }'
fi
