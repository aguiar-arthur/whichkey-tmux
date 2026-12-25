#!/usr/bin/env bash
# Run after @whichkey-delay, once by the prefix key and again after a group
# key chosen in the popup. If the client is still waiting in a key table and
# nothing happened since, pop up the bindings your config defines there,
# laid out in columns.
#
# Usage: auto.sh <client> <pane> <seq> <state> [<path>]
#
# <seq> is the client's sequence number (see lib/automode.sh) when the prefix
# was pressed; a newer prefix press on the same client cancels this run.
# <state> is WK_STATE_FORMAT expanded at the same moment. <path> lists the
# tables above this one, space-separated, when a group key led here: the
# popup's title shows it, and BSpace goes back up.
# tmux has no "a key was pressed" signal, and after a repeat (-r) binding the
# client stays in the prefix table, so a changed state is how we tell that a
# key did something (resized, moved to another pane or window...).
#
# The steps in main() share the script's settings and pass their results on
# in UPPERCASE variables (bash 3.2 cannot return arrays).

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/quote.sh
source "$CURRENT_DIR/lib/quote.sh"
# shellcheck source=lib/options.sh
source "$CURRENT_DIR/lib/options.sh"
# shellcheck source=lib/tmux.sh
source "$CURRENT_DIR/lib/tmux.sh"
# shellcheck source=lib/bindings.sh
source "$CURRENT_DIR/lib/bindings.sh"
# shellcheck source=lib/keys.sh
source "$CURRENT_DIR/lib/keys.sh"
# shellcheck source=lib/layout.sh
source "$CURRENT_DIR/lib/layout.sh"
# shellcheck source=lib/automode.sh
source "$CURRENT_DIR/lib/automode.sh"
# shellcheck source=lib/style.sh
source "$CURRENT_DIR/lib/style.sh"
# shellcheck source=lib/debug.sh
source "$CURRENT_DIR/lib/debug.sh"

debug_init "$@"
utf8_locale

client=$1
pane=$2
seq=$3
state=$4
path=$5

# Space between columns.
GAP=4

# still_waiting <var>: sets <var> to the client's key table and succeeds if
# the popup should still be shown: the client is in a table other than root,
# with no newer prefix press and no change of state.
still_waiting() {
	local _table _seq _state _seq_format
	seq_format _seq_format "$client"
	read_formats "$client" _table '#{client_key_table}' _seq "$_seq_format" _state "$WK_STATE_FORMAT"
	printf -v "$1" '%s' "$_table"
	[ "$_table" != root ] && [ "$_seq" = "$seq" ] && [ "$_state" = "$state" ]
}

# read_settings: the client size and every option, in one round-trip.
read_settings() {
	read_formats "$client" \
		width '#{client_width}' \
		height '#{client_height}' \
		version '#{version}' \
		prefix '#{@whichkey-prefix}' \
		prefix2 '#{@whichkey-prefix2}' \
		label_width '#{@whichkey-label-width}' \
		delay '#{@whichkey-delay}' \
		key_style '#{@whichkey-key-style}' \
		group_style '#{@whichkey-group-style}' \
		border_lines '#{@whichkey-border-lines}' \
		exclude '#{@whichkey-exclude}' \
		popup_defaults '#{@whichkey-popup-defaults}'
	WK_TMUX_VERSION=$version
	label_width=${label_width:-$WK_DEFAULT_LABEL_WIDTH}
	delay=${delay:-$WK_DEFAULT_DELAY}
	border_lines=${border_lines:-$WK_DEFAULT_BORDER_LINES}
	popup_defaults=${popup_defaults:-$WK_DEFAULT_POPUP_DEFAULTS}
	style_sgr key_sgr "${key_style:-$WK_DEFAULT_KEY_STYLE}"
	style_sgr group_sgr "${group_style:-$WK_DEFAULT_GROUP_STYLE}"
}

# add_cell <index>: add binding <index> to the cells: CELL_KEYS,
# CELL_LABELS and CELL_IS_GROUP; their widest key and label as KEY_WIDTH and
# TEXT_WIDTH; and GROUP_KEYS, the group keys as a space-separated list with
# leading and trailing spaces.
add_cell() {
	local key=${WK_KEYS[$1]} label
	binding_label label "$1"
	truncate_label label "$label" "$label_width" "…"
	if [ -n "${WK_GROUP[$1]}" ]; then
		CELL_IS_GROUP+=(1)
		GROUP_KEYS="$GROUP_KEYS$key "
	else
		CELL_IS_GROUP+=(0)
	fi
	CELL_KEYS+=("$key")
	CELL_LABELS+=("$label")
	[ "${#key}" -le "$KEY_WIDTH" ] || KEY_WIDTH=${#key}
	[ "${#label}" -le "$TEXT_WIDTH" ] || TEXT_WIDTH=${#label}
}

# select_cells: a cell (add_cell) for each binding your config defines,
# then, as @whichkey-popup-defaults says, for tmux's own. Sets BACK to 1 if
# BSpace should go back up the path. Fails if there are no cells.
select_cells() {
	local i key yours=0
	CELL_KEYS=() CELL_LABELS=() CELL_IS_GROUP=()
	GROUP_KEYS=" " KEY_WIDTH=0 TEXT_WIDTH=0 BACK=0
	[ -z "$path" ] || BACK=1
	for ((i = 0; i < ${#WK_KEYS[@]}; i++)); do
		key=${WK_KEYS[$i]}
		[ "$key" != BSpace ] || BACK=0
		[ "${WK_IS_USER[$i]}" = 1 ] || continue
		# Our stand-ins for send-prefix (see whichkey.tmux) are plumbing.
		case $key in
		"$prefix" | "$prefix2") is_prefix_standin "$key" "${WK_COMMANDS[$i]}" && continue ;;
		esac
		add_cell "$i"
		# The plugin's own keys (the catalog, the search) do not make a
		# config: a fresh install still gets tmux's bindings.
		case ${WK_COMMANDS[$i]} in *"$CURRENT_DIR/"*) ;; *) yours=$((yours + 1)) ;; esac
	done
	if want_defaults "$yours"; then
		for ((i = 0; i < ${#WK_KEYS[@]}; i++)); do
			[ "${WK_IS_USER[$i]}" = 0 ] && ! is_excluded "$i" "$exclude" && add_cell "$i"
		done
	fi
	[ "${#CELL_KEYS[@]}" -gt 0 ]
}

# want_defaults <yours>: whether tmux's own bindings join the popup, given
# how many of yours it shows (@whichkey-popup-defaults).
want_defaults() {
	case $popup_defaults in
	on | yes | 1) return 0 ;;
	off | no | 0) return 1 ;;
	esac
	[ "$1" -eq 0 ]
}

# lay_out: arrange the cells in the client (grid_layout), in PAGES pages if
# they do not fit. NEXT_KEY and PREV_KEY turn them: the keys of the catalog's
# pages, unless this table binds them, since every key must reach tmux.
# Without a free NEXT_KEY there is one page, and it says how many are missing.
lay_out() {
	local max_rows=$((height - 4)) taken=" ${WK_KEYS[*]} " hint='more (99/99)'
	[ "$max_rows" -ge 1 ] || max_rows=1
	CELL=$((KEY_WIDTH + 3 + TEXT_WIDTH)) PAGES=1 NEXT_KEY='' PREV_KEY=''
	# The popup's border and padding take 4 columns.
	grid_layout "${#CELL_KEYS[@]}" "$CELL" "$GAP" $((width - 4)) "$max_rows"
	[ "$SHOWN" -lt "${#CELL_KEYS[@]}" ] || return 0
	free_key NEXT_KEY "$taken" C-n NPage
	[ -n "$NEXT_KEY" ] || return 0
	free_key PREV_KEY "$taken" C-p PPage
	# The last cell of a page names the key: make room for it.
	[ "${#NEXT_KEY}" -le "$KEY_WIDTH" ] || KEY_WIDTH=${#NEXT_KEY}
	[ "${#hint}" -le "$TEXT_WIDTH" ] || TEXT_WIDTH=${#hint}
	CELL=$((KEY_WIDTH + 3 + TEXT_WIDTH))
	grid_layout "${#CELL_KEYS[@]}" "$CELL" "$GAP" $((width - 4)) "$max_rows"
	grid_pages "${#CELL_KEYS[@]}"
	[ "$PAGES" -gt 1 ] || NEXT_KEY='' PREV_KEY=''
}

# render_pages: print every page, each ended by a form feed.
render_pages() {
	local page
	for ((page = 1; page <= PAGES; page++)); do
		render_grid "$page"
		printf '\f'
	done
}

# render_grid <page>: print a page of the grid laid out by lay_out, each cell
# as "key → label", with one space of padding. If there are more pages, the
# last cell is the key that turns them.
render_grid() {
	local r c i n line color key label total=${#CELL_KEYS[@]} start=$((($1 - 1) * SHOWN))
	local dim=$'\e[2m' reset=$'\e[0m'
	for ((r = 0; r < ROWS; r++)); do
		line=" "
		for ((c = 0; c < COLS; c++)); do
			i=$((c * ROWS + r))
			n=$((start + i))
			[ "$c" -eq 0 ] || [ "$i" -gt "$SHOWN" ] || printf -v line '%s%*s' "$line" "$GAP" ''
			if [ "$i" -lt "$SHOWN" ] && [ "$n" -ge "$total" ]; then
				# The last page may not be full: keep its columns.
				printf -v line '%s%*s' "$line" "$CELL" ''
			elif [ "$i" -lt "$SHOWN" ] || { [ "$i" -eq "$SHOWN" ] && [ "$PAGES" -gt 1 ]; }; then
				color=$reset
				if [ "$i" -eq "$SHOWN" ]; then
					key=$NEXT_KEY label="more ($1/$PAGES)" color=$dim
				else
					key=${CELL_KEYS[$n]} label=${CELL_LABELS[$n]}
					[ "${CELL_IS_GROUP[$n]}" = 1 ] && color=$group_sgr
				fi
				# Pad by hand: printf pads by bytes, which misaligns
				# multibyte characters such as accented letters.
				printf -v line '%s%*s%s%s%s %s→%s %s%s%s%*s' "$line" \
					$((KEY_WIDTH - ${#key})) '' "$key_sgr" "$key" "$reset" \
					"$dim" "$reset" "$color" "$label" "$reset" $((TEXT_WIDTH - ${#label})) ''
			elif [ "$i" -eq "$SHOWN" ] && [ "$SHOWN" -lt "$total" ]; then
				printf -v line '%s%s… %d more%s' "$line" "$dim" $((total - SHOWN)) "$reset"
			fi
		done
		printf '%s\n' "$line"
	done
}

# show_popup <content-file>: draw the grid, if nothing happened while it was
# being built. popup.sh removes the file once it has shown it.
show_popup() {
	local now popup_width title
	# A key pressed while we were building the grid already ran its binding.
	if ! still_waiting now || [ "$now" != "$table" ]; then
		rm -f "$1"
		return
	fi
	popup_width=$((COLS * CELL + (COLS - 1) * GAP + 4))
	# The path leading here, then this table: " prefix › window ". The
	# title is a format: a "#" in a table name must stay literal.
	title="${path:+${path// / › } › }$table"
	format_escape title " $title "
	[ "$popup_width" -le "$width" ] || popup_width=$width
	tmux display-popup -c "$client" -t "$pane" -E -b "$border_lines" -T "$title" \
		-x C -y S -w "$popup_width" -h $((ROWS + 2)) \
		"$CURRENT_DIR/popup.sh" "$client" "$pane" "$table" "$1" \
		"$seq" "$delay" "$GROUP_KEYS" "$path" "$BACK" "$NEXT_KEY" "$PREV_KEY" ||
		rm -f "$1"
}

main() {
	local content
	still_waiting table || return
	read_settings
	load_bindings "$table"
	select_cells || return

	lay_out
	content=$(mktemp "${TMPDIR:-/tmp}/whichkey.XXXXXX")
	render_pages >"$content"
	show_popup "$content"
}

main
exit 0
