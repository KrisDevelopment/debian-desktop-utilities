#!/bin/bash

set -e

# Check if whiptail is installed
if ! command -v whiptail &>/dev/null; then
	echo "whiptail is not installed, but it is required for this script to function. Please install it using your package manager."
	exit 1
fi

# Function to list disks with their GUIDs
list_disks() {
	echo "Available disks and their GUIDs:"
	sudo lsblk -o NAME,UUID,MOUNTPOINT,FSTYPE,SIZE | grep -v "loop"
	echo ""
}

# Function to add selected disk to /etc/fstab
add_to_fstab() {
	read -p "Enter the disk's UUID you want to mount permanently (e.g., a1b2c3d4-e5f6-7890-abcd-1234567890ab): " uuid

	home_dir=$(eval echo ~$USER)
	default_mount_point="$home_dir/mnt/$uuid"

	read -e -p "Enter the mount point (e.g., /mnt/mydisk) or leave empty for \"$default_mount_point\": " mountpoint

	if [ -z "$mountpoint" ]; then
		mountpoint=$default_mount_point
	fi

	read -p "Enter the filesystem type (e.g., ext4, xfs, btrfs, auto): " fstype

	if [ -z "$fstype" ]; then
		echo "Filesystem type cannot be empty."
		exit 1
	fi

	if [ "$fstype" == "auto" ]; then
		echo "Auto-detecting filesystem type..."
		fstype=$(sudo lsblk -o FSTYPE -n "/dev/disk/by-uuid/$uuid")
		echo "Detected filesystem type: $fstype"
	fi

	read -p "Enter the mount options (e.g., defaults, nofail): " options
	read -p "Enter the username that should own the mount point or leave empty for \"$USER\": " username

	if [ -z "$username" ]; then
		username=$USER
	fi

	# Backup existing fstab
	sudo cp /etc/fstab /etc/fstab.bak

	# Create mount point if it doesn't exist
	if [ ! -d "$mountpoint" ]; then
		sudo mkdir -p "$mountpoint"
	fi

	# Add the entry to /etc/fstab
	echo "UUID=$uuid $mountpoint $fstype $options 0 2" | sudo tee -a /etc/fstab

	# Mount the disk
	sudo mount -a

	# Change ownership of the mount point
	# sudo chown -R "$username":"$username" "$mountpoint"

	# Set permissions (optional)
	# sudo chmod -R 755 "$mountpoint"

	echo "The disk has been mounted and added to /etc/fstab successfully."
	echo "Ownership of the mount point has been set to $username."
}

# List removable disks, USB devices, and SD/MMC cards for destructive operations.
list_devices() {
	devices=()
	device_menu=()

	while IFS= read -r device_name; do
		[[ -n "$device_name" ]] || continue
		removable=$(lsblk -dnro RM "$device_name" | tr -d '[:space:]')
		hotplug=$(lsblk -dnro HOTPLUG "$device_name" | tr -d '[:space:]')
		transport=$(lsblk -dnro TRAN "$device_name" | tr -d '[:space:]')
		base_name=${device_name##*/}
		if [[ "$removable" != "1" && "$hotplug" != "1" && "$transport" != "usb" && "$base_name" != mmcblk[0-9]* ]]; then
			continue
		fi

		device_size=$(lsblk -dnro SIZE "$device_name" | xargs)
		device_model=$(lsblk -dnro MODEL "$device_name" | xargs)
		devices+=("$device_name")
		device_menu+=("$(( ${#devices[@]} - 1 ))" "$device_name  $device_size  ${device_model:-unknown model}")
	done < <(lsblk -dpnro NAME,TYPE | awk '$2 == "disk" {print $1}')

	if ((${#devices[@]} == 0)); then
		echo "No removable USB disks or SD/MMC cards were found."
		return 1
	fi
}

# Function to show a menu of devices
select_device() {
	if device_selection=$(whiptail --title "Select Device" --menu "Choose removable media to format:" 18 78 8 "${device_menu[@]}" 3>&1 1>&2 2>&3); then
		if [[ ! "$device_selection" =~ ^[0-9]+$ ]] || ((device_selection >= ${#devices[@]})); then
			echo "Invalid device selection: $device_selection" >&2
			return 1
		fi
		device=${devices[$device_selection]}
		echo "Selected device: $device"
	else
		echo "Operation cancelled."
		return 1
	fi
}

format_device() {
	local mode=$1
	local script_path="$script_dir/format-sdcard.sh"
	if [[ ! -f "$script_path" ]]; then
		echo "Formatter not found: $script_path" >&2
		return 1
	fi
	bash "$script_path" "$device" "$mode"
}

# DRAW SCRIPT MENU
echo "This is a collection of disk utilities such as helping you format/mount/unmount a disk permanently or temporarily on your system, create bootable USB, and more."

echo "Select action:"
options=(
	"Permanent Mount Device"
	"Temporary Mount Device" 
	"Mount NFS" 
	"Unmount" 
	"Format disk or flash" 
	"Format SD Card" 
	"Show Disk I/O" 
	"Show Disk Space" 
	"List Devices"
	"Create Bootable USB")
script_dir=$(dirname "$(realpath "$0")")

select option in "${options[@]}"; do
	case $option in
	"Permanent Mount Device")
		list_disks
		add_to_fstab
		break
		;;
	"Temporary Mount Device")
		# run ./mount-temp.sh

		script_path="$script_dir/mount-temp.sh"

		if [ -f "$script_path" ]; then
			bash "$script_path"
		else
			echo "Script not found: $script_path"
			exit 1
		fi

		break
		;;

	"Mount NFS")
		# run ./mount-nfs.sh

		script_path="$script_dir/mount-nfs.sh"

		if [ -f "$script_path" ]; then
			bash "$script_path"
		else
			echo "Script not found: $script_path"
			exit 1
		fi

		break
		;;
	"Unmount")
		# unmounts the disk using ./unmount.sh

		script_path="$script_dir/unmount.sh"

		if [ -f "$script_path" ]; then
			bash "$script_path"
		else
			echo "Script not found: $script_path"
			exit 1
		fi

		break
		;;
	"Format disk or flash")
		if list_devices && select_device; then
			format_device removable
		fi
		break
		;;
	"Format SD Card")
		if list_devices && select_device; then
			format_device sd-card
		fi
		break
		;;
	"Show Disk I/O")
		sudo iotop -ao || {
			echo "iotop is not installed. Please install it using your package manager."
			exit 1
		}
	
		break
		;;

	"Show Disk Space")
		# run ./show-disk-space.sh

		script_path="$script_dir/show-disk-space.sh"

		if [ -f "$script_path" ]; then
			bash "$script_path"
		else
			echo "Script not found: $script_path"
			exit 1
		fi

		break
		;;

	"List Devices")
		# runs ./ls-devices.sh

		script_path="$script_dir/ls-devices.sh"
		bash "$script_path" || {
			echo "Script not found: $script_path"
			exit 1
		}
		break
		;;

	"Create Bootable USB")
		# runs ./create-boot-usb-safe.sh
		script_path="$script_dir/create-boot-usb-safe.sh"
		if [ -f "$script_path" ]; then
			bash "$script_path"
		else
			echo "Script not found: $script_path"
			exit 1
		fi

		break
		;;
	*)
		echo "Invalid option. Please select a valid option."
		;;
	esac
done
