#!/usr/bin/env bash

set -u


if [[ -t 1 ]]; then
  reset=$'\033[m'
  orange=$'\033[33;1m'
  blue=$'\033[34;1m'
  red=$'\033[31;1m'
else
  reset=""; orange=""; blue=""; red=""
fi


version="1.0.5"
logo="drozer"

port=5555
start=1
end=254
parallel=50
nc_timeout="0.5"
all=0

prefix=""
results=""
count=0
target=""
answer=""
spinner_pid=""
declare -a ips=()


error()   { printf '%s[ERROR]%s %s\n'   "$orange" "$reset" "$*" >&2; }
warning() { printf '%s[WARN]%s %s\n'    "$orange"  "$reset" "$*"; }
ok()      { printf '%s[OK]%s %s\n'      "$orange"  "$reset" "$*"; }

center() {
  local text="${1:-}"
  local term_width=${COLUMNS:-80}
  local filler="$(printf '%0.1s' -{1..500})"

  local left=$(( (term_width - ${#text} - 2) / 2 ))
  local right=$(( (term_width - ${#text} - 2) - left ))
  (( left < 0 )) && left=0
  (( right < 0 )) && right=0

  local line="${blue}${filler:0:left} ${orange}${text} ${blue}${filler:0:right}${reset}"
  printf '%s\n' "$line"
}

show_logo() {
  center "$logo"
}

usage() {
  show_logo
  cat <<EOF

drozer ${version} — ADB device scanner on the local network (port ${port})

 Usage:
   ./drozer.sh [--start N] [--end N] [--port N] [--all]
               [--help] [--version]

 Options:
   --start N   first host of the /24 (1-254, default 1)
   --end N     last host of the /24 (1-254, default 254)
   --port N    ADB port (default 5555)
   --all       connect via adb to all IPs (with retry)
   --help, -h  this help
   --version, -v show version

 Lab only: scan just your own network/authorized devices.
EOF
}

check_dependencies() {
  local dep
  for dep in adb nc seq xargs timeout; do
    type -P "$dep" &>/dev/null || {
      error "missing $dep"
      return 1
    }
  done
}

validate_range() {
  if ! [[ "$start" =~ ^[0-9]+$ && "$end" =~ ^[0-9]+$ && "$port" =~ ^[0-9]+$ ]]; then
    error "invalid range/port: --start $start --end $end --port $port"
    return 1
  fi
  start=$((10#$start)); end=$((10#$end)); port=$((10#$port))
  if (( start < 1 || end > 254 || start > end || port < 1 || port > 65535 )); then
    error "range/port out of range (start/end: 1-254, start <= end)"
    return 1
  fi
}

validate_prefix() {
  local ip="${prefix}.1" o1 o2 o3 o4 octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r o1 o2 o3 o4 <<< "$ip"
  for octet in "$o1" "$o2" "$o3" "$o4"; do
    (( 10#$octet >= 0 && 10#$octet <= 255 )) || return 1
  done
}

detect_prefix() {
  prefix=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' | head -1 | cut -d. -f1-3)
  [[ -z "$prefix" ]] && prefix=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' | cut -d. -f1-3)
  [[ -z "$prefix" ]] && prefix=$(ifconfig 2>/dev/null | awk '/inet / && !/127\./ {print $2}' | head -1 | cut -d. -f1-3)
  [[ -n "$prefix" ]] || { error "could not detect the network"; return 1; }
}

start_spinner() {
  [[ -t 1 ]] || return 0
  ( local sp=('⠋' '⠙' '⠚' '⠞' '⠖' '⠦' '⠴' '⠲' '⠳' '⠏') i=0
    local dots=("" "." ".." "...") frame=0 dot_idx=0
    while true; do
      dot_idx=$(( (frame / 10) % 4 ))
      printf '\r%s[%s%s%s]%s Scanning %s.%s-%s:%s%s%s' \
        "$blue" "$orange" "${sp[$i]}" "$blue" "$orange" \
        "$prefix" "$start" "$end" "$port" "${dots[$dot_idx]}" "$reset"
      i=$(( (i + 1) % 10 )); frame=$((frame + 1)); sleep 0.1
    done ) &
  spinner_pid=$!
}

stop_spinner() {
  [[ -n "$spinner_pid" ]] || return 0
  kill "$spinner_pid" 2>/dev/null || true
  wait "$spinner_pid" 2>/dev/null || true
  spinner_pid=""
  printf '\r\033[K'
}

scan() {
  printf '%sLooking for devices on %s.%s-%s:%s ...%s\n' \
    "$orange" "$prefix" "$start" "$end" "$port" "$reset"

  start_spinner
  trap 'stop_spinner; warning "Interrupted."; exit 130' INT TERM

  results=$(seq "$start" "$end" | xargs -P "$parallel" -I{} bash -c 'timeout "$2" nc -z -w1 "$1" "$3" 2>/dev/null && echo "$1"' _ "$prefix.{}" "$nc_timeout" "$port" | sort -t. -k4 -n)

  trap - INT TERM
  stop_spinner

  [[ -n "$results" ]] || { warning "no device found"; return 1; }
  count=$(printf '%s\n' "$results" | tr -d ' ' | wc -l)
}

list_results() {
  ips=()
  [[ -t 1 ]] && clear || true
  center "found: $count"
  local ip n=0
  while IFS= read -r ip; do
    [[ -n "$ip" ]] || continue
    ips+=("$ip"); n=$((n + 1))
    printf '  %s%2d)%s %s%s:%s%s\n' "$orange" "$n" "$reset" "$orange" "$ip" "$port" "$reset"
  done <<< "$results"
  printf '\n'
}

connect_one() {
  local ip="$1" attempt state
  for attempt in 1 2; do
    adb connect "${ip}:${port}" >/dev/null 2>&1 || true
    state=$(adb devices 2>/dev/null | awk -v dev="${ip}:${port}" '$1==dev {print $2}')

    if [[ "$state" == "device" ]]; then
      ok "Connected: ${ip}:${port}"
      return 0
    elif [[ "$state" == "unauthorized" ]]; then
      error "Not authorized: ${ip}:${port} (authorize debugging on the device)"
      return 1
    elif [[ "$attempt" -eq 1 && ( "$state" == "offline" || -z "$state" ) ]]; then
      warning "No response/offline, retrying: ${ip}:${port}"
      adb disconnect "${ip}:${port}" >/dev/null 2>&1 || true
      sleep 1
    else
      error "Failed: ${ip}:${port} — ${state:-no response}"
      return 1
    fi
  done
}

connect_all() {
  answer=""
  read -r -p "${orange}Connect via adb to all ${#ips[@]} IPs found? (y/N): ${reset}" answer || answer=""
  [[ "$answer" =~ ^[Yy]$ ]] || { warning "Batch connection canceled."; return 0; }

  local ip connected=0
  target=""
  for ip in "${ips[@]}"; do
    if connect_one "$ip"; then
      connected=$((connected + 1))
      [[ -n "$target" ]] || target="${ip}:${port}"
    fi
  done

  ok "Connected: ${connected}/${#ips[@]}"
  adb devices 2>/dev/null || true
  (( connected > 0 ))
}

connect_menu() {
  (( all == 0 )) || { connect_all; return $?; }

  answer=""
  read -r -p "${blue}(${orange}connect${blue})${red}> ${reset}" answer || answer=""
  [[ -n "$answer" ]] || { warning "no IP selected. Exiting."; return 0; }

  if [[ ! "$answer" =~ ^[0-9]+$ ]] || (( 10#$answer < 1 || 10#$answer > ${#ips[@]} )); then
    error "invalid selection: $answer"
    return 1
  fi

  local idx=$((10#$answer - 1))
  connect_one "${ips[$idx]}" && target="${ips[$idx]}:${port}"
}


main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --start)
        [[ $# -ge 2 ]] || { error "--start needs a number"; return 2; }
        start="$2"; shift 2 ;;
      --start=*)   start="${1#--start=}"; shift ;;
      --end)
        [[ $# -ge 2 ]] || { error "--end needs a number"; return 2; }
        end="$2"; shift 2 ;;
      --end=*)     end="${1#--end=}"; shift ;;
      --port)
        [[ $# -ge 2 ]] || { error "--port needs a number"; return 2; }
        port="$2"; shift 2 ;;
      --port=*)    port="${1#--port=}"; shift ;;
      --all)       all=1; shift ;;
      --help|-h)   usage; return 0 ;;
      --version|-v) echo "drozer ${version}"; return 0 ;;
      *)           error "unknown option: $1"; usage >&2; return 2 ;;
    esac
  done

  [[ -t 1 ]] && clear || true
  show_logo
  printf '\n'

  check_dependencies || return 1
  validate_range      || return 1
  detect_prefix       || return 1

  answer=""
  read -r -p "${orange}Prefix /24 [${prefix}]: ${reset}" answer || answer=""
  prefix="${answer:-$prefix}"
  validate_prefix || {
    error "invalid prefix: $prefix"
    return 1
  }

  scan || return 0
  list_results
  connect_menu
}; main "$@"
