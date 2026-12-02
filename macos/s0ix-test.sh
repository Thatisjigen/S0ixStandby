#!/bin/bash
# s0ix-test.sh: the checks we keep repeating, one subcommand each. Read-only
# except "sleep" (puts the machine to sleep) and "batt start" (writes a small
# state file in /var/tmp).
#
#   sudo bash macos/s0ix-test.sh <command> [args]
#
#   quick              after a wake: SLP_S0, LPM substates, C-states, GPU reset,
#                      wake source, last sleep/wake lines, new reports this boot
#   sleep [secs]       one RTC-timed sleep (default 120 s), then "quick" and the
#                      battery drop over the sleep
#   batt start|stop    raw battery capacity before / after a long sleep (lid
#                      close): mAh, %/h and approximate watts in between
#   night              the last user sleep (not maintenance): length, dark
#                      wakes, battery gauge drop, wake reason
#   pci                -s0ixpcidump sections (PCIe link PM, PMC LTR at halt)
#   gpu [since]        GPU stalls / restarts / panics since a time
#                      ("YYYY-MM-DD HH:MM", default: this boot)
#   stall              at a GPU stall, BEFORE restarting: WhateverXe state,
#                      display power, recent display/sleep events, to a file
#   wifi [time]        Wi-Fi reconnect timeline after the last full wake (or a time)
#   all                quick + pci + gpu
#
# Output goes to the screen and to ./s0ix-test-<date>.log (appended).
# Host name and user name are not printed; MAC addresses are masked in "wifi",
# but Wi-Fi network names can appear there: review before posting.

[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
LOG="s0ix-test-$(date +%Y%m%d).log"
REPORTS=/Library/Logs/DiagnosticReports
BATT_STATE=/var/tmp/s0ix-test-batt

out() { tee -a "$LOG"; }
hdr() { printf '\n== %s  (%s)\n' "$1" "$(date '+%Y-%m-%d %H:%M:%S')" | out; }
prop() { ioreg -rd1 -c S0ixStandby -w0 | sed -n "s/^ *\"$1\" = //p" | head -1; }
boot_time() { sysctl -n kern.boottime | sed -E 's/^[^0-9]*([0-9]+).*/\1/'; }   # "{ sec = N, usec = M } ..." -> N

raw_batt() {   # current mAh, max mAh, mV
	ioreg -rn AppleSmartBattery | awk -F' = ' '
		/"AppleRawCurrentCapacity"/ {c=$2} /"AppleRawMaxCapacity"/ {m=$2} /^ *"Voltage"/ {v=$2}
		END {print c+0, m+0, v+0}'
}

new_reports() {   # panic / GPU restart / shutdown stall reports since boot
	# The date in the file name is the event time; the files' own timestamps
	# change when macOS processes or submits them.
	local since; since=$(boot_time)
	find "$REPORTS" -maxdepth 1 \( -name '*.panic' -o -name '*.gpuRestart' -o -name '*.shutdownStall' \) ! -name '.*' 2>/dev/null |
	while read -r f; do
		local b d t
		b=$(basename "$f")
		d=$(echo "$b" | grep -Eo '[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}' | head -1)
		[ -n "$d" ] || continue
		t=$(date -j -f '%Y-%m-%d-%H%M%S' "$d" +%s 2>/dev/null) || continue
		[ "$t" -ge "$since" ] && echo "$d  $b"
	done | sort | sed 's/^[^ ]*  /  /'
}

cmd_quick() {
	hdr "quick"
	{
	echo "kexts: $(kextstat 2>/dev/null | grep -Eo '(S0ixStandby|WhateverXe) \([0-9.]+\)' | tr '\n' ' ')"
	bash "$HERE/s0ix-status.sh" 2>/dev/null | grep -E 'S0ix \(SLP_S0\)|Asleep \(TSC\)|"Last LPM substates"|"Last C-state percent"|GPU reset =|retained-GT hook \(|"Last wake source"|"Sleep count"|"Last SLP_S0 blockers at halt"|"LAN PCI power state"|"LTR ignore last sleep"|"ISH PCI|"HDA PCI power state"|"Wi-Fi driver"'
	echo "last sleep/wake:"
	pmset -g log | grep -E "Entering Sleep|Wake from|DarkWake from" | tail -3 | sed 's/^/  /'
	echo "new reports this boot:"
	r=$(new_reports); echo "${r:-  none}"
	} 2>&1 | out
}

cmd_sleep() {
	local secs=${1:-120}
	if pmset -g batt | grep -q "AC Power" && nvram boot-args 2>/dev/null | grep -q -- -s0ixacnortc; then
		echo "On AC with -s0ixacnortc: RTC wakes are blocked. Unplug or remove the flag."; exit 1
	fi
	hdr "sleep ${secs} s"
	read -r c0 m0 _ < <(raw_batt)
	local wt0; wt0=$(sysctl -n kern.waketime)
	echo "battery before: ${c0}/${m0} mAh" | out
	pmset relative wake "$secs" >/dev/null
	sync
	pmset sleepnow >/dev/null
	for _ in $(seq 1 $(( (secs + 600) / 2 ))); do
		sleep 2
		[ "$(sysctl -n kern.waketime)" != "$wt0" ] && break
	done
	sleep 6   # S0ixStandby publishes ~0.5 s after the wake; give it margin
	read -r c1 _ _ < <(raw_batt)
	echo "battery after:  ${c1}/${m0} mAh (drop $((c0 - c1)) mAh)" | out
	cmd_quick
}

cmd_batt() {
	case "${1:-}" in
	start)
		read -r c m v < <(raw_batt)
		echo "$(date +%s) $c $m $v" > "$BATT_STATE"
		hdr "batt start"
		echo "raw ${c}/${m} mAh, ${v} mV. Now close the lid (on battery); run 'batt stop' after the wake." | out
		;;
	stop)
		[ -f "$BATT_STATE" ] || { echo "No 'batt start' recorded."; exit 1; }
		read -r t0 c0 m0 v0 < "$BATT_STATE"
		read -r c1 _ v1 < <(raw_batt)
		hdr "batt stop"
		awk -v t0="$t0" -v t1="$(date +%s)" -v c0="$c0" -v c1="$c1" -v m="$m0" -v v0="$v0" -v v1="$v1" 'BEGIN{
			h=(t1-t0)/3600; d=c0-c1; mv=(v0+v1)/2/1000;
			printf "elapsed %.2f h, %d -> %d mAh (drop %d mAh)\n", h, c0, c1, d;
			if (h>0) printf "%.1f mAh/h = %.2f %%/h of %d mAh = ~%.2f W at %.2f V (includes time awake)\n", d/h, 100*d/m/h, m, d/h*mv/1000, mv }' | out
		rm -f "$BATT_STATE"
		;;
	*) echo "usage: batt start|stop"; exit 1 ;;
	esac
}

cmd_night() {
	hdr "last user sleep"
	pmset -g log | grep -E "Entering Sleep|Wake from|DarkWake from" > /tmp/s0ix-test-pm.$$
	local start; start=$(grep "Entering Sleep" /tmp/s0ix-test-pm.$$ | grep -v "Maintenance Sleep" | tail -1)
	if [ -z "$start" ]; then echo "no user sleep in the pmset log" | out; rm -f /tmp/s0ix-test-pm.$$; return; fi
	local st; st=$(echo "$start" | cut -c1-19)
	awk -v st="$st" 'substr($0,1,19) >= st' /tmp/s0ix-test-pm.$$ > /tmp/s0ix-test-pm2.$$
	# The first full wake ends the sleep; "DarkWake from" lines also contain
	# "Wake from", so match the type column ("+0200 Wake<TAB>Wake from"; pmset
	# separates the columns with spaces and a tab).
	local wake; wake=$(grep -E '[+-][0-9]{4}[[:space:]]+Wake[[:space:]]+Wake from' /tmp/s0ix-test-pm2.$$ | head -1)
	# Dark wakes between the sleep and that wake (all of them if not woken yet).
	local wt; wt=$(echo "$wake" | cut -c1-19)
	local darks; darks=$(awk -v wt="$wt" '/DarkWake from/ && (wt == "" || substr($0,1,19) < wt) {n++} END{print n+0}' /tmp/s0ix-test-pm2.$$)
	{
	echo "slept: $start" | cut -c1-140
	echo "woke:  ${wake:-(not yet)}" | cut -c1-140
	echo "dark wakes in between: $darks"
	if [ -n "$wake" ]; then
		awk -v a="$start" -v b="$wake" 'BEGIN{
			cmd="date -j -f \"%Y-%m-%d %H:%M:%S\" \"" substr(a,1,19) "\" +%s"; cmd | getline s; close(cmd);
			cmd="date -j -f \"%Y-%m-%d %H:%M:%S\" \"" substr(b,1,19) "\" +%s"; cmd | getline e; close(cmd);
			match(a,/Charge:[0-9]+/); ca=substr(a,RSTART+7,RLENGTH-7);
			match(b,/Charge:[0-9]+/); cb=substr(b,RSTART+7,RLENGTH-7);
			ac=(a ~ /Using AC/ && b ~ /Using AC/);
			h=(e-s)/3600; printf "length %.2f h, gauge %s%% -> %s%%", h, ca, cb;
			if (ac) printf " (on AC: no drain figure)";
			else if (h>0 && ca!="" && cb!="") printf " = %.2f %%/h", (ca-cb)/h; printf "\n" }'
	fi
	} | out
	rm -f /tmp/s0ix-test-pm.$$ /tmp/s0ix-test-pm2.$$
	cmd_quick
}

cmd_pci() {
	hdr "pci (-s0ixpcidump)"
	if ! ioreg -rd1 -c S0ixStandby -w0 | grep -q '"PCIe link PM'; then
		echo "no PCIe report: boot with -s0ixpcidump (report appears ~30-60 s after boot)" | out; return
	fi
	bash "$HERE/s0ix-status.sh" 2>/dev/null | sed -n '/^== PCIe link PM (awake)/,/^== Deep Idle/p' | sed '$d' | out
	prop "LTR ignore" | sed 's/^/LTR ignore: /' | out
}

cmd_gpu() {
	local since=${1:-}
	if [ -z "$since" ]; then since=$(date -r "$(boot_time)" '+%Y-%m-%d %H:%M:%S'); fi
	hdr "gpu since $since"
	{
	echo "reports this boot:"
	r=$(new_reports); echo "${r:-  none}"
	echo "GPU stall / restart lines:"
	log show --start "$since" --predicate 'eventMessage CONTAINS[c] "checkGPUProgress" OR eventMessage CONTAINS[c] "GPURestart" OR eventMessage CONTAINS[c] "GPU hang" OR eventMessage CONTAINS[c] "userspace watchdog"' 2>/dev/null |
		grep -v '^Timestamp' | awk '{print "  " $1 " " $2 " " substr($0, index($0,$8))}' | cut -c1-200 | tail -20
	} | out
}

cmd_stall() {
	local f; f="s0ix-stall-$(date +%Y%m%d-%H%M%S).txt"
	hdr "stall capture -> $f"
	{
	echo "== $(date)"
	echo "kexts: $(kextstat 2>/dev/null | grep -Eo '(S0ixStandby|WhateverXe) \([0-9.]+\)' | tr '\n' ' ')"
	echo "uptime: $(uptime)"
	echo "== WhateverXe (registry root)"
	ioreg -d 1 -l | grep -E '"TGL(S0|CSB|Host)(SleepHook|WakeTrace|Lifecycle|CSB12|Live|IRQCount|SubmitCount|WaitCount|LoadCount|CSBCount|ModeAtInit|EvidenceRoutes|ObservationRouted)' | cut -c1-400
	echo "== display power"
	bash "$HERE/s0ix-status.sh" 2>/dev/null | sed -n '/^== Display power/,/^== Deep Idle/p' | sed '$d'
	echo "== display / sleep events"
	pmset -g log | grep -E "Display is turned|Wake from|Entering Sleep|DarkWake from" | tail -8
	echo "== reports this boot"
	new_reports
	} > "$f" 2>&1
	echo "saved $f ($(wc -l < "$f") lines). Restart afterwards; attach it with the .gpuRestart head." | out
}

cmd_wifi() {
	local w=${1:-}
	if [ -z "$w" ]; then w=$(pmset -g log | grep -E '[+-][0-9]{4}[[:space:]]+Wake[[:space:]]+Wake from' | tail -1 | cut -c1-19); fi
	[ -n "$w" ] || { echo "no wake found"; return; }
	hdr "wifi after $w"
	log show --start "$w" --style compact 2>/dev/null \
		--predicate '(process == "kernel" AND (eventMessage CONTAINS[c] "itlwm" OR eventMessage CONTAINS[c] "Wake reason" OR eventMessage CONTAINS[c] "LINK" OR eventMessage CONTAINS[c] "assoc" OR eventMessage CONTAINS[c] "firmware")) OR process == "airportd" OR process == "configd"' |
		grep -iE "wake|firmware|scan|assoc|auth|link|dhcp|lease|joined" | head -40 | cut -c1-200 |
		sed -E 's/([0-9a-f]{2}:){5}[0-9a-f]{2}/<MAC>/gI' | out
}

case "${1:-}" in
	quick) cmd_quick ;;
	sleep) cmd_sleep "${2:-}" ;;
	batt)  cmd_batt "${2:-}" ;;
	night) cmd_night ;;
	pci)   cmd_pci ;;
	gpu)   cmd_gpu "${2:-}" ;;
	stall) cmd_stall ;;
	wifi)  cmd_wifi "${2:-}" ;;
	all)   cmd_quick; cmd_pci; cmd_gpu ;;
	*) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
