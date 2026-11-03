#!/usr/bin/env bash

set -Eeuo pipefail

# Disk tools (wipefs, parted, partprobe, mkfs.*) live in sbin dirs that user PATHs often omit.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

report_failure() {
	local line=$1
	local command=$2
	local status=$3
	printf 'ERROR: formatting failed at line %s: %s (exit status %s).\n' "$line" "$command" "$status" >&2
	exit "$status"
}
trap 'report_failure "$LINENO" "$BASH_COMMAND" "$?"' ERR

fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

if (($# < 1 || $# > 2)); then
	printf 'Usage: %s /dev/DEVICE [removable|sd-card]\n' "$0" >&2
	exit 2
fi

for command_name in lsblk readlink findmnt wipefs parted shred sudo; do
	command -v "$command_name" >/dev/null 2>&1 || fail "Required command not found: $command_name. Install its package and try again."
done

requested_device=$1
mode=${2:-sd-card}
[[ "$mode" == removable || "$mode" == sd-card ]] || fail "Unknown format mode '$mode'. Expected 'removable' or 'sd-card'."
[[ -b "$requested_device" ]] || fail "Not a block device: $requested_device"
device=$(readlink -f -- "$requested_device")
[[ $(lsblk -dnro TYPE "$device" | tr -d '[:space:]') == disk ]] || fail "Select a whole disk, not a partition: $requested_device"

base_name=${device##*/}
removable=$(lsblk -dnro RM "$device" | tr -d '[:space:]')
hotplug=$(lsblk -dnro HOTPLUG "$device" | tr -d '[:space:]')
transport=$(lsblk -dnro TRAN "$device" | tr -d '[:space:]')
if [[ "$removable" != 1 && "$hotplug" != 1 && "$transport" != usb && "$base_name" != mmcblk[0-9]* ]]; then
	fail "Refusing non-removable disk $device (RM=$removable HOTPLUG=$hotplug TRAN=${transport:-unknown})."
fi

root_source=$(findmnt -nro SOURCE /)
if [[ -b "$root_source" ]]; then
	while IFS= read -r root_device; do
		[[ $(readlink -f -- "$root_device") != "$device" ]] || fail "Refusing to format $device because it contains the running system's root filesystem."
	done < <(lsblk -snpro NAME "$root_source")
fi

declare -a formatter_names=()
declare -a formatter_paths=()
while IFS= read -r formatter_name; do
	formatter_path=$(type -P "$formatter_name" || true)
	[[ -n "$formatter_path" ]] || continue
	formatter_names+=("$formatter_name")
	formatter_paths+=("$formatter_path")
done < <(compgen -c | awk '/^mkfs\./ {print}' | sort -u)

if [[ "$mode" == sd-card ]]; then
	fat_formatter=''
	exfat_formatter=''
	for index in "${!formatter_names[@]}"; do
		case "${formatter_names[$index]}" in
			mkfs.fat|mkfs.vfat) [[ -n "$fat_formatter" ]] || fat_formatter=${formatter_paths[$index]} ;;
			mkfs.exfat) exfat_formatter=${formatter_paths[$index]} ;;
		esac
	done
	sd_filesystems=()
	sd_formatters=()
	if [[ -n "$fat_formatter" ]]; then
		sd_filesystems+=(fat32)
		sd_formatters+=("$fat_formatter")
	fi
	if [[ -n "$exfat_formatter" ]]; then
		sd_filesystems+=(exfat)
		sd_formatters+=("$exfat_formatter")
	fi
	((${#sd_filesystems[@]} > 0)) || fail 'No supported SD-card formatter found. Install dosfstools (FAT32) or exfatprogs (exFAT).'
	printf 'Choose SD card filesystem (press Enter for FAT32 when available):\n'
	for index in "${!sd_filesystems[@]}"; do
		case "${sd_filesystems[$index]}" in
			fat32) description='FAT32 (widest compatibility)' ;;
			exfat) description='exFAT (recommended for SDXC cards)' ;;
		esac
		printf '  %d) %s\n' "$((index + 1))" "$description"
	done
	read -r -p 'Filesystem [1]: ' filesystem_choice || fail 'Could not read filesystem selection.'
	filesystem_choice=${filesystem_choice:-1}
	[[ "$filesystem_choice" =~ ^[0-9]+$ ]] || fail "Invalid SD card filesystem choice: $filesystem_choice"
	choice_index=$((10#$filesystem_choice - 1))
	((choice_index >= 0 && choice_index < ${#sd_filesystems[@]})) || fail "Invalid SD card filesystem choice: $filesystem_choice"
	filesystem=${sd_filesystems[$choice_index]}
	mkfs_command=${sd_formatters[$choice_index]}
	mkfs_arguments=()
	case "$filesystem" in
		fat32) mkfs_arguments=(-F 32 -n SDCARD) ;;
		exfat) mkfs_arguments=(-L SDCARD) ;;
	esac
else
	((${#formatter_names[@]} > 0)) || fail 'No mkfs.* filesystem formatters were found on PATH.'
	printf 'Installed filesystem formatters for %s:\n' "$device"
	for index in "${!formatter_names[@]}"; do
		printf '  %d) %s\n' "$((index + 1))" "${formatter_names[$index]#mkfs.}"
	done
	read -r -p 'Filesystem number: ' filesystem_choice || fail 'Could not read filesystem selection.'
	[[ "$filesystem_choice" =~ ^[0-9]+$ ]] || fail "Invalid filesystem choice: $filesystem_choice"
	choice_index=$((10#$filesystem_choice - 1))
	((choice_index >= 0 && choice_index < ${#formatter_names[@]})) || fail "Invalid filesystem choice: $filesystem_choice"
	filesystem=${formatter_names[$choice_index]#mkfs.}
	mkfs_command=${formatter_paths[$choice_index]}
	mkfs_arguments=()
fi

read -r -p 'Zero-fill the entire device (slow, leaves no recoverable data)? [y/N]: ' zero_choice || fail 'Could not read zero-fill selection.'
[[ "$zero_choice" =~ ^[Yy]$ ]] && zero_fill=yes || zero_fill=no

quick_format=no
if [[ "$filesystem" == ntfs ]]; then
	read -r -p 'Quick format, skipping the zeroing mkfs.ntfs does by default (faster)? [Y/n]: ' quick_choice || fail 'Could not read quick-format selection.'
	if [[ ! "$quick_choice" =~ ^[Nn]$ ]]; then
		quick_format=yes
		mkfs_arguments+=(-f)
	fi
fi

size=$(lsblk -dnro SIZE "$device" | xargs)
model=$(lsblk -dnro MODEL "$device" | xargs)
printf '\nTarget: %s\nSize:   %s\nModel:  %s\nFilesystem: %s\nZero-fill: %s\nQuick format: %s\n' "$device" "$size" "${model:-unknown}" "$filesystem" "$zero_fill" "$quick_format"
printf 'WARNING: this will erase all data and partitions on the target.\n'
read -r -p "Type '$base_name' exactly to continue: " confirmation || fail 'Could not read confirmation.'
[[ "$confirmation" == "$base_name" ]] || { printf 'Cancelled; device was not changed.\n'; exit 0; }

# Ask for the sudo password now, before any change is made to the device.
sudo -v || fail 'sudo authentication failed; device was not changed.'

printf 'Unmounting filesystems on %s...\n' "$device"
while IFS= read -r block_device; do
	while IFS= read -r mountpoint; do
		[[ -n "$mountpoint" ]] || continue
		printf '  Unmounting %s from %s\n' "$block_device" "$mountpoint"
		sudo umount -- "$mountpoint" || fail "Could not unmount $mountpoint. Close applications using it and retry; no formatting was started."
	done < <(lsblk -lnpo MOUNTPOINT "$block_device")
done < <(lsblk -lnpo NAME "$device")

if [[ "$zero_fill" == yes ]]; then
	printf 'Zero-filling %s (this can take a long time)...\n' "$device"
	sudo shred --iterations=0 --zero --verbose "$device"
fi
printf 'Removing existing filesystem and partition signatures...\n'
sudo wipefs --all --force "$device"
printf 'Creating an MBR partition table and one partition...\n'
sudo parted --script --align optimal "$device" mklabel msdos
case "$filesystem" in
	fat|fat16|fat32|vfat) partition_type=fat32 ;;
	exfat|ntfs) partition_type=ntfs ;; # Use MBR type 0x07, shared by exFAT and NTFS.
	swap) partition_type=linux-swap ;;
	*) partition_type='' ;;
esac
if [[ -n "$partition_type" ]]; then
	sudo parted --script --align optimal "$device" mkpart primary "$partition_type" 1MiB 100%
else
	# For other filesystems, use the standard Linux MBR partition type.
	sudo parted --script --align optimal "$device" mkpart primary 1MiB 100%
fi
if [[ "$filesystem" == fat32 || "$filesystem" == fat || "$filesystem" == vfat ]]; then
	sudo parted --script "$device" set 1 boot on
fi

if command -v partprobe >/dev/null 2>&1; then
	sudo partprobe "$device"
fi
if command -v udevadm >/dev/null 2>&1; then
	sudo udevadm settle
fi

partition=''
for attempt in {1..10}; do
	partition=$(lsblk -lnpo NAME,TYPE "$device" | awk '$2 == "part" {print $1; exit}')
	[[ -n "$partition" ]] && break
	sleep 1
done
[[ -n "$partition" ]] || fail "Partition device did not appear after partitioning $device. Check the device and system logs before retrying."

printf 'Creating %s filesystem on %s...\n' "$filesystem" "$partition"
sudo "$mkfs_command" "${mkfs_arguments[@]}" "$partition"
sync
printf 'Success: %s was partitioned and formatted as %s.\n' "$device" "$filesystem"
