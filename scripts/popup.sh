#!/usr/bin/env bash
# Runs inside the auto popup: shows the grid, reads one key and hands it to
# the key table, so every key works, including ones not listed.
#
# Usage: popup.sh <client> <pane> <table> <content-file> <seq> <delay-ms>
#                 <group-keys> <path> <back> <next-key> <prev-key>
#
# <group-keys> is a space-separated list (with leading and trailing spaces) of
# keys that switch to another table; choosing one schedules auto.sh again so
# that table gets its own popup after the delay. <path> lists the tables
# above this one (see auto.sh). <back> is 1 if BSpace goes back to the table
# above: there is one, and this table does not bind BSpace itself.
# <next-key> and <prev-key> turn the pages of <content-file>, each ended by a
# form feed; empty if there is one page or no key is free (see lay_out).

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/quote.sh
source "$CURRENT_DIR/lib/quote.sh"
# shellcheck source=lib/keys.sh
source "$CURRENT_DIR/lib/keys.sh"
# shellcheck source=lib/input.sh
source "$CURRENT_DIR/lib/input.sh"
# shellcheck source=lib/automode.sh
source "$CURRENT_DIR/lib/automode.sh"
# shellcheck source=lib/debug.sh
source "$CURRENT_DIR/lib/debug.sh"

debug_init "$@"

client=$1
pane=$2
table=$3
content=$4
seq=$5
delay=$6
group_keys=$7
path=$8
back=$9
next_key=${10}
prev_key=${11}

# load_pages: read the content file into PAGES.
load_pages() {
	local page
	PAGES=()
	while IFS= read -r -d $'\f' page; do
		# No newline after the last row: at the bottom of the popup it would
		# scroll the first row out of sight.
		PAGES+=("${page%$'\n'}")
	done <"$content"
	rm -f "$content"
}

# choose_key <var>: show the pages, turning them, until any other key. (Not
# "_key" here: decode_key has a local of that name.)
choose_key() {
	local _pressed _page=0
	while :; do
		printf '\e[?25l\e[H\e[2J%s' "${PAGES[$_page]}"
		read_key _pressed
		case $_pressed in
		'') break ;;
		"$next_key") _page=$(((_page + 1) % ${#PAGES[@]})) ;;
		"$prev_key") _page=$(((_page + ${#PAGES[@]} - 1) % ${#PAGES[@]})) ;;
		*) break ;;
		esac
	done
	printf -v "$1" '%s' "$_pressed"
}

# forward_key <key>: close the popup first, so the key reaches the key table
# rather than the popup, then press it there. A group key also schedules
# auto.sh after the delay, like the prefix key does, one level deeper.
forward_key() {
	local key=$1 seconds run follow=()
	case $group_keys in
	*" $key "*)
		ms_to_seconds seconds "$delay"
		auto_command run "$client" "$pane" "$seq" "${path:+$path }$table"
		follow=(\; run-shell -b -d "$seconds" -t "$pane" "$run")
		;;
	esac
	press_args "$client" "$table" "$key"
	tmux display-popup -C -c "$client" \; "${PRESS[@]}" "${follow[@]}"
}

# go_back: show the popup of the table above this one, at once.
go_back() {
	local parent=${path##* } above='' run
	case $path in *" "*) above=${path% *} ;; esac
	auto_command run "$client" "$pane" "$seq" "$above"
	tmux display-popup -C -c "$client" \; switch-client -c "$client" -T "$parent" \
		\; run-shell -b -t "$pane" "$run"
}

main() {
	local key
	# Raw input before drawing anything, so a key typed the moment the popup
	# appears is neither echoed nor held back waiting for Enter.
	raw_input
	load_pages
	choose_key key
	if [ -z "$key" ]; then
		tmux display-popup -C -c "$client" \; switch-client -c "$client" -T root
	elif [ "$key" = BSpace ] && [ "$back" = 1 ]; then
		go_back
	else
		forward_key "$key"
	fi
}

main
