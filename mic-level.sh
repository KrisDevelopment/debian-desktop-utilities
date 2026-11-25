#!/usr/bin/env bash

# mic-level.sh - set a microphone input level that survives a restart.
#
# Debian 12 uses PipeWire + WirePlumber. WirePlumber stores the input level
# per device *route* in ~/.local/state/wireplumber/default-routes. Going
# through `wpctl set-volume` is what updates that state; changing ALSA alone
# does not. This script is a small TUI/GUI front end for that, plus optional
# helpers for the default microphone, mute, WirePlumber's fallback level for
# devices it has never seen, and the ALSA mixer snapshot.

set -u

WPCTL=(timeout 10 wpctl)
STATE_WP="$HOME/.config/wireplumber/main.lua.d/41-mic-default.lua"
WP_STATE_DIR="$HOME/.local/state/wireplumber"
UI_MODE=tui

usage() {
    cat <<EOF
Usage: $(basename "$0") [--tui|--gui|--list]

  --tui   whiptail menu (default in a terminal)
  --gui   zenity dialogs (default when launched from a desktop file)
  --list  print detected input sources: id|description|volume|default
EOF
}

need() {
    command -v "$1" >/dev/null 2>&1 || { echo "Missing required tool: $1" >&2; exit 1; }
}

# ---------------------------------------------------------------- data

read_sources() {
    SOURCES=()
    local line id desc vol def pct
    while IFS= read -r line; do
        id=$(printf '%s\n' "$line" | grep -oE '[0-9]+\.' | head -1 | tr -d '.')
        [ -n "$id" ] || continue
        desc=$(printf '%s\n' "$line" | sed -E 's/^[^0-9]*[0-9]+\.[[:space:]]*//; s/[[:space:]]*\[vol:.*$//; s/[[:space:]]*$//')
        vol=$(printf '%s\n' "$line" | grep -oE '\[vol:[[:space:]]*[0-9.]+\]' | grep -oE '[0-9.]+' | tail -1)
        [ -n "$vol" ] || vol=1
        pct=$(awk -v v="$vol" 'BEGIN { printf "%d", v * 100 + 0.5 }')
        def=no
        [[ "$line" == *'*'* ]] && def=yes
        SOURCES+=("$id|$desc|$pct|$def")
    done < <("${WPCTL[@]}" status 2>/dev/null | awk '/Sources:/{n++} n==1 && /\[vol:/')
}

source_field() {
    printf '%s\n' "$1" | cut -d'|' -f"$2"
}

find_source() {
    local wanted="$1" entry
    SELECTED=""
    for entry in "${SOURCES[@]}"; do
        if [ "$(source_field "$entry" 1)" = "$wanted" ]; then
            SELECTED="$entry"
            return 0
        fi
    done
    return 1
}

default_entry() {
    local entry
    for entry in "${SOURCES[@]}"; do
        [ "$(source_field "$entry" 4)" = yes ] && { printf '%s\n' "$entry"; return 0; }
    done
    printf '%s\n' "${SOURCES[0]}"
}

mute_state() {
    timeout 8 pactl list sources 2>/dev/null | awk -v d="$1" '
        /Description:/ { desc = substr($0, index($0, ":") + 2); sub(/^[ \t]+/, "", desc) }
        /Mute:/ { mute = $2 }
        desc == d { print mute; exit }
    '
}

# ---------------------------------------------------------------- actions

apply_volume() {
    "${WPCTL[@]}" set-volume "$1" "$2%"
}

set_default() {
    "${WPCTL[@]}" set-default "$1"
}

toggle_mute() {
    "${WPCTL[@]}" set-mute "$1" toggle
}

# WirePlumber's input default is linear: GUI 40% -> 0.4^3 = 0.064.
# This goes in the user config directory: no root needed, and WirePlumber
# 0.4 loads ~/.config/wireplumber/main.lua.d/*.lua (verified in the log).
set_startup_default() {
    local pct="$1" linear content dir err
    linear=$(awk -v p="$pct" 'BEGIN { printf "%.6f", (p / 100) ^ 3 }')
    content="device_defaults.properties[\"default-input-volume\"] = $linear"
    dir=$(dirname "$STATE_WP")
    if ! err=$(mkdir -p "$dir" 2>&1); then
        printf 'Could not create %s: %s\n' "$dir" "$err" >&2
        return 1
    fi
    if ! err=$(printf '%s\n' "$content" > "$STATE_WP" 2>&1); then
        printf 'Could not write %s: %s\n' "$STATE_WP" "$err" >&2
        return 1
    fi
    printf '%s\n' "$linear"
}

save_alsa_state() {
    local err
    if command -v pkexec >/dev/null 2>&1; then
        err=$(pkexec alsactl store 2>&1)
    else
        err=$(sudo alsactl store 2>&1)
    fi
    if [ -n "$err" ]; then
        printf '%s\n' "$err" >&2
        return 1
    fi
}

# ---------------------------------------------------------------- UI helpers

ui_intro() {
    ui_info "What this tool does" \
"PipeWire/WirePlumber keeps the microphone level per device, in:
  $WP_STATE_DIR/default-routes

WirePlumber starts unknown sources at 100%, which is usually why a level
you set is gone after a reboot. This tool changes the level through wpctl,
so the value is written to that state file and survives a restart.

Nothing is changed until you confirm an action."
}

ui_confirm() {
    local title="$1" text="$2"
    if [ "$UI_MODE" = gui ]; then
        zenity --question --title="$title" --text="$text"
    else
        whiptail --yesno "$text" 16 76 3>&1 1>&2 2>&3
    fi
}

ui_info() {
    local title="$1" text="$2"
    if [ "$UI_MODE" = gui ]; then
        zenity --info --title="$title" --text="$text"
    else
        whiptail --msgbox "$text" 16 76 3>&1 1>&2 2>&3
    fi
}

ui_error() {
    local title="$1" text="$2"
    if [ "$UI_MODE" = gui ]; then
        zenity --error --title="$title" --text="$text"
    else
        whiptail --msgbox "ERROR: $text" 14 76 3>&1 1>&2 2>&3
    fi
}

ui_cancelled() {
    ui_info "Cancelled" "No changes were made."
}

# Shared confirmation + application for the volume change.
ui_set_level() {
    local id="$1" desc="$2" pct="$3" newpct linear
    if [ "$UI_MODE" = gui ]; then
        newpct=$(zenity --scale --title="Input level" \
            --text="$desc - current level: ${pct}%

Drag to the level you want. The level is saved per device." \
            --min-value=0 --max-value=100 --step=1 --value="$pct") || { ui_cancelled; return 0; }
    else
        newpct=$(whiptail --title "Input level" --inputbox \
"$desc - current level: ${pct}%

WirePlumber stores this level per device in:
  $WP_STATE_DIR/default-routes
alsamixer alone will not persist it.

Enter a whole number from 0 to 100:" \
            17 76 "$pct" 3>&1 1>&2 2>&3) || { ui_cancelled; return 0; }
    fi

    if ! [[ "$newpct" =~ ^[0-9]+$ ]] || [ "$newpct" -gt 100 ]; then
        ui_error "Invalid level" "Please enter a whole number from 0 to 100."
        return 0
    fi
    if [ "$newpct" = "$pct" ]; then
        ui_info "No change" "$desc is already at ${pct}%."
        return 0
    fi

    if ui_confirm "Confirm input level" \
"$desc
Level: ${pct}%  ->  ${newpct}%

Command: wpctl set-volume $id ${newpct}%
Saved in: $WP_STATE_DIR/default-routes

Apply this change?"; then
        if apply_volume "$id" "$newpct"; then
            ui_info "Input level updated" \
"$desc is now at ${newpct}%.

WirePlumber has written the new level to:
  $WP_STATE_DIR/default-routes

It should remain at this level after the next restart."
        else
            ui_error "Failed" "Could not change the level of $desc."
        fi
    else
        ui_cancelled
    fi
}

# Shared advanced options.
ui_advanced() {
    local pct="$1" startup linear result
    if [ "$UI_MODE" = gui ]; then
        startup=$(zenity --entry --title="Startup default" \
            --text="WirePlumber starts sources it has never seen at 100%.

Enter a startup level (0-100), or leave empty to skip:" \
            --entry-text="$pct") || return 0
    else
        startup=$(whiptail --title "Startup default" --inputbox \
"WirePlumber starts sources it has never seen at 100%. That is often the
cause of the microphone jumping back to full level.

Enter a startup level (0-100), or leave empty to skip:" \
            16 76 "$pct" 3>&1 1>&2 2>&3) || return 0
    fi

    [ -z "$startup" ] && return 0
    if ! [[ "$startup" =~ ^[0-9]+$ ]] || [ "$startup" -gt 100 ]; then
        ui_error "Invalid level" "Please enter a whole number from 0 to 100."
        return 0
    fi
    linear=$(awk -v p="$startup" 'BEGIN { printf "%.6f", (p / 100) ^ 3 }')

    if ui_confirm "Confirm startup default" \
"Create: $STATE_WP

Contents:
  device_defaults.properties[\"default-input-volume\"] = $linear

That makes new/unknown microphones start at ${startup}% instead of 100%.
No administrator rights are needed - this is your own user config.
It takes effect after WirePlumber is restarted or you log in again.

Write this file?"; then
        if result=$(set_startup_default "$startup" 2>&1) && [ -f "$STATE_WP" ]; then
            ui_info "Startup default written" \
"Created $STATE_WP with linear value $result (${startup}% on the slider).

WirePlumber will apply this after its next restart / your next login."
        else
            ui_error "Failed" "Could not write $STATE_WP.

$result"
        fi
    else
        ui_cancelled
    fi

    if ui_confirm "Save ALSA mixer state" \
"Also save the current ALSA mixer values to /var/lib/alsa/asound.state?

This preserves hardware gain/boost settings across boot. It needs
administrator rights (pkexec/sudo). WirePlumber may still override the
device level at login, so this is a secondary measure."; then
        if result=$(save_alsa_state 2>&1); then
            ui_info "ALSA state saved" "Current mixer values were written to /var/lib/alsa/asound.state."
        else
            ui_error "Failed" "Could not save the ALSA mixer state.

$result

Administrator rights are needed here; you can skip this step."
        fi
    fi
}

# ---------------------------------------------------------------- TUI

run_tui() {
    need whiptail
    local choice entry id desc pct def muted summary
    local -a items
    ui_intro
    while true; do
        read_sources
        [ "${#SOURCES[@]}" -gt 0 ] || { ui_error "No inputs" "No audio input sources were found."; return 1; }

        if [ -z "${SELECTED:-}" ] || ! find_source "$(source_field "$SELECTED" 1)"; then
            SELECTED=$(default_entry)
        fi
        id=$(source_field "$SELECTED" 1)
        desc=$(source_field "$SELECTED" 2)
        pct=$(source_field "$SELECTED" 3)
        def=$(source_field "$SELECTED" 4)
        muted=$(mute_state "$desc")
        [ -n "$muted" ] || muted="unknown"

        summary="Selected input: $desc
Level: ${pct}%   Default: $def   Muted: $muted

Saved state: $WP_STATE_DIR/default-routes"

        choice=$(whiptail --title "Microphone level" --menu "$summary" 23 78 10 \
            "1" "Select microphone..." \
            "2" "Set input level (now ${pct}%)" \
            "3" "Set as default microphone" \
            "4" "Toggle mute" \
            "5" "Explanation and current state" \
            "6" "Advanced: startup default + ALSA state" \
            "7" "Quit" 3>&1 1>&2 2>&3) || return 0

        case "$choice" in
            1)
                items=()
                for entry in "${SOURCES[@]}"; do
                    items+=( "$(source_field "$entry" 1)" \
                             "$(source_field "$entry" 2)  ($(source_field "$entry" 3)%, default: $(source_field "$entry" 4))" )
                done
                entry=$(whiptail --title "Select microphone" \
                    --default-item "$id" \
                    --menu "Choose the input to work on. The number on the left is its PipeWire id." \
                    18 78 10 "${items[@]}" 3>&1 1>&2 2>&3) || continue
                find_source "$entry" || { ui_error "Selection" "That microphone is no longer available."; return 0; }
                ui_info "Microphone selected" \
"You selected: $(source_field "$SELECTED" 2)
Current level: $(source_field "$SELECTED" 3)%

Use 'Set input level' from the main menu to change it."
                ;;
            2) ui_set_level "$id" "$desc" "$pct" ;;
            3)
                if [ "$def" = yes ]; then
                    ui_info "Already default" "$desc is already the default input."
                elif ui_confirm "Confirm default microphone" \
"Make '$desc' the default input for new applications?

Command: wpctl set-default $id
Saved in: $WP_STATE_DIR/default-nodes

Apply?"; then
                    if set_default "$id"; then
                        SELECTED=$(printf '%s\n' "$SELECTED" | sed 's/|no$/|yes/')
                        ui_info "Default updated" "$desc is now the default input. Saved in $WP_STATE_DIR/default-nodes."
                    else
                        ui_error "Failed" "Could not set $desc as the default input."
                    fi
                else
                    ui_cancelled
                fi
                ;;
            4)
                if ui_confirm "Confirm mute toggle" \
"Toggle mute for '$desc'?

Current mute state: $muted

Command: wpctl set-mute $id toggle"; then
                    if toggle_mute "$id"; then
                        ui_info "Mute toggled" "Mute was toggled for $desc. Reopen this menu to see the new state."
                    else
                        ui_error "Failed" "Could not toggle mute for $desc."
                    fi
                else
                    ui_cancelled
                fi
                ;;
            5)
                ui_info "Explanation and current state" \
"$summary

PipeWire 0.4 / WirePlumber 0.4 stores the level per device route.
- Unknown/new sources default to 100% input; this tool can override that.
- Levels set only with alsamixer/amixer are not saved by WirePlumber.
- Per-application capture sliders are separate and also start at 100%."
                ;;
            6) ui_advanced "$pct" ;;
            7|*) return 0 ;;
        esac
    done
}

# ---------------------------------------------------------------- GUI

run_gui() {
    need zenity
    local choice entry id desc pct def muted summary
    local -a args
    ui_intro
    while true; do
        read_sources
        [ "${#SOURCES[@]}" -gt 0 ] || { ui_error "No inputs" "No audio input sources were found."; return 1; }

        if [ -z "${SELECTED:-}" ] || ! find_source "$(source_field "$SELECTED" 1)"; then
            SELECTED=$(default_entry)
        fi
        id=$(source_field "$SELECTED" 1)
        desc=$(source_field "$SELECTED" 2)
        pct=$(source_field "$SELECTED" 3)
        def=$(source_field "$SELECTED" 4)
        muted=$(mute_state "$desc")
        [ -n "$muted" ] || muted="unknown"

        summary="Selected: $desc
Level: ${pct}%
Default: $def
Muted: $muted"

        # NOTE: zenity --radiolist expects TRUE/FALSE in column 1.
        # The id goes in hidden column 2, which is also the printed column.
        args=(--list --radiolist --title="Select microphone"
              --text="$summary

Choose the input to work on, then click OK.
The level is saved per device and survives a restart."
              --column="Use" --column="ID" --column="Microphone" --column="Level" --column="Default"
              --hide-column=2 --print-column=2 --width=760 --height=380)
        for entry in "${SOURCES[@]}"; do
            local state=FALSE
            [ "$(source_field "$entry" 1)" = "$id" ] && state=TRUE
            args+=( "$state" "$(source_field "$entry" 1)" "$(source_field "$entry" 2)" \
                    "$(source_field "$entry" 3)%" "$(source_field "$entry" 4)" )
        done
        choice=$(zenity "${args[@]}") || return 0
        find_source "$choice" || { ui_error "Selection" "Could not find that microphone. Please try again."; return 0; }

        id=$(source_field "$SELECTED" 1)
        desc=$(source_field "$SELECTED" 2)
        pct=$(source_field "$SELECTED" 3)
        def=$(source_field "$SELECTED" 4)

        action=$(zenity --list --title="Microphone level" \
            --text="Selected: $desc (${pct}%, default: $def)

What would you like to do?" \
            --column="Action" --width=620 --height=320 \
            "Set input level" \
            "Set as default microphone" \
            "Toggle mute" \
            "Explanation and current state" \
            "Advanced: startup default + ALSA state" \
            "Quit") || return 0

        case "$action" in
            "Set input level") ui_set_level "$id" "$desc" "$pct" ;;
            "Set as default microphone")
                if [ "$def" = yes ]; then
                    ui_info "Already default" "$desc is already the default input."
                elif ui_confirm "Confirm default microphone" \
"Make '$desc' the default input for new applications?

Command: wpctl set-default $id
Saved in: $WP_STATE_DIR/default-nodes

Apply?"; then
                    if set_default "$id"; then
                        SELECTED=$(printf '%s\n' "$SELECTED" | sed 's/|no$/|yes/')
                        ui_info "Default updated" "$desc is now the default input. Saved in $WP_STATE_DIR/default-nodes."
                    else
                        ui_error "Failed" "Could not set $desc as the default input."
                    fi
                else
                    ui_cancelled
                fi
                ;;
            "Toggle mute")
                if ui_confirm "Confirm mute toggle" \
"Toggle mute for '$desc'?

Current mute state: $muted

Command: wpctl set-mute $id toggle"; then
                    if toggle_mute "$id"; then
                        ui_info "Mute toggled" "Mute was toggled for $desc. Reopen the tool to see the new state."
                    else
                        ui_error "Failed" "Could not toggle mute for $desc."
                    fi
                else
                    ui_cancelled
                fi
                ;;
            "Explanation and current state")
                ui_info "Explanation and current state" \
"Selected: $desc
Level: ${pct}%
Default: $def
Muted: $muted
Saved state: $WP_STATE_DIR/default-routes

PipeWire 0.4 / WirePlumber 0.4 stores the level per device route.
- Unknown/new sources default to 100% input; the advanced option overrides that.
- Levels set only with alsamixer/amixer are not saved by WirePlumber.
- Per-application capture sliders are separate and also start at 100%."
                ;;
            "Advanced: startup default + ALSA state") ui_advanced "$pct" ;;
            "Quit"|*) return 0 ;;
        esac
    done
}

# ---------------------------------------------------------------- main

need wpctl
MODE="${1:-}"
case "$MODE" in
    --tui)  UI_MODE=tui; run_tui ;;
    --gui)  UI_MODE=gui; run_gui ;;
    --list) read_sources; printf '%s\n' "${SOURCES[@]}" ;;
    -h|--help|help) usage ;;
    "")     if [ -t 0 ]; then UI_MODE=tui; run_tui; else UI_MODE=gui; run_gui; fi ;;
    *)      echo "Unknown option: $MODE" >&2; usage; exit 1 ;;
esac
