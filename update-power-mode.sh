#!/bin/bash

# Set the CPU power mode based on whether the laptop is running on battery or AC power
# Note: Governors don't work on all CPUs. This script sets the clock speeds to the maximum or minimum using the scaling_max_freq file.

# Sleep a little to allow the system to detect the battery status when mode changes
# Sometimes the battery status is not updated immediately.
sleep 1


#!/bin/bash

# Find first available battery
battery_path="/sys/class/power_supply/BAT0"
system_config="/etc/u-power-mode.conf"
script_path=$(realpath $0)

uninstall() {
  echo "Uninstalling update-power-mode service"

  # Stop and disable the service if it is currently registered with systemd.
  sudo systemctl disable --now update-power-mode.service 2>/dev/null || true
  sudo update-rc.d -f update-power-mode remove 2>/dev/null || true

  # Remove the udev hook and SysV init script created by the installer.
  sudo rm -f /etc/udev/rules.d/99-power-mode.rules /etc/init.d/update-power-mode

  echo "Reloading udev rules"
  sudo udevadm control --reload-rules
  sudo systemctl daemon-reload

  echo "Done"
}

# Handle uninstall before checking for a battery, so this works on desktops too.
if [ "$1" = "-u" ] || [ "$1" = "--uninstall" ]; then
  uninstall
  exit $?
fi

# ensure BAT0 is present
if [ ! -d $battery_path ]; then

  # Find first available battery
  battery_path="/sys/class/power_supply/BAT1"

  # ensure BAT0 is present
  if [ ! -d $battery_path ]; then
    echo "Error: Battery path not found - $battery_path"
    exit 1
  fi
fi

# Discharging means the laptop is running on battery
battery_mode=$(cat $battery_path/status)

is_interactive_shell=0
if [ -t 0 ]; then
  is_interactive_shell=1
  echo "Interactive shell detected"
fi


# List only -l

if [ "$1" = "-l" ]; then
  cpufreq-info | grep "current policy" | uniq
  echo "Battery mode: $battery_mode"
  exit 0
fi

# ========================
# Usage: 
# ========================

echo "=== update-power-mode.sh [options] ==="
echo "Supported single options:"
echo "  -m [Mhz]: Manual mode, set the max CPU frequency to [Mhz]"
echo "  -p: Force performance mode"
echo "  -s: Force powersave mode"
echo "  -h: Display this help message"
echo "  -l: Show current power mode"
echo "  -t, --tui: Interactive TUI menu (requires fzf)"
echo "  -i: Install as a service"
echo "  -u, --uninstall: Remove the installed service and udev rule"
echo "  -set-config-min-cpu [Mhz]: Set the user-defined minimum CPU frequency to [Mhz] (effective in powersave mode)"
echo "======================================"

if [ "$1" = "-h" ]; then
  exit 0
fi

# ========================
# Install as a service
# ========================

# Makes udev rule to run the script when AC power is changed
install()
{

  echo $(dirname "$(readlink -f "$0")")
  script_dir_arg=$(dirname "$(readlink -f "$0")")

  # RUN ON AC CHANGE
  echo "Installing as a service"

  # Create a udev rule to run the script when AC power is changed
  echo "Creating udev rule"

  # Switch to battery mode
  sudo echo "SUBSYSTEM==\"power_supply\", ATTR{online}==\"0\", RUN+=\"$script_path\"" | sudo tee /etc/udev/rules.d/99-power-mode.rules
  # Switch to AC power
  sudo echo "SUBSYSTEM==\"power_supply\", ATTR{online}==\"1\", RUN+=\"$script_path\"" | sudo tee -a /etc/udev/rules.d/99-power-mode.rules

  # Reload the udev rules
  echo "Reloading udev rules"
  sudo udevadm control --reload-rules

  # RUN ON BOOT
  echo "Making the install run on boot..."
  # copy the script from /resources/update-power-mode to init.d
  echo "Copying to /etc/init.d"
  sudo cp $script_dir_arg/resources/update-power-mode /etc/init.d/update-power-mode

  # replace SCRIPT_DIR= with the actual script directory of update-power-mode.sh
  sudo sed -i "s|SCRIPT_DIR=.*|SCRIPT_DIR=$script_dir_arg|" /etc/init.d/update-power-mode
  
  sudo chmod +x /etc/init.d/update-power-mode
  # reload the init.d scripts
  sudo systemctl daemon-reload
  sudo update-rc.d update-power-mode defaults
  # enable the service
  sudo systemctl enable update-power-mode

  echo "Done"
  exit 0
}

if [ "$1" = "-i" ]; then
  install
fi


# ========================
# Config management
# ========================

# Read-write system-wide config
get_config_min_cpu() {
  # Get the minimum user-defined CPU frequency for all users. 
  # The config file is expected to have a line like "MIN_CPU_FREQUENCY=800" (in MHz)
  if [ -f $system_config ]; then
    min_cpu_frequency=$(grep "MIN_CPU_FREQUENCY" $system_config | cut -d= -f2)
    echo $min_cpu_frequency
  else
    echo ""
  fi
}

set_config_min_cpu() {
  # Set the minimum user-defined CPU frequency for all users. 
  # The config file is expected to have a line like "MIN_CPU_FREQUENCY=800" (in MHz)
  if [ -f $system_config ]; then
    if grep -q "MIN_CPU_FREQUENCY" $system_config; then
      sudo sed -i "s/MIN_CPU_FREQUENCY=.*/MIN_CPU_FREQUENCY=$1/" $system_config
    else
      echo "MIN_CPU_FREQUENCY=$1" | sudo tee -a $system_config
    fi
  else
    echo "MIN_CPU_FREQUENCY=$1" | sudo tee $system_config
  fi

  sudo chmod 644 $system_config
}

# ========================
# Logic
# ========================

set_frequency=0
forced_performance=0
forced_powersave=0

if [ "$1" = "-m" ]; then
  if [ -z "$2" ]; then
    echo "Error: Missing frequency value"
    exit 1
  fi
  set_frequency=$2
elif [ "$1" = "-p" ]; then
  forced_performance=1
elif [ "$1" = "-s" ]; then
  forced_powersave=1
elif [ "$1" = "-set-config-min-cpu" ]; then
  if [ -z "$2" ]; then
    echo "Error: Missing frequency value"
    exit 1
  fi
  set_config_min_cpu $2
  echo "Set user-defined minimum CPU frequency to $2 MHz. Exiting."
  exit 0
fi

# Install cpufrequtils if not installed
if ! dpkg -s cpufrequtils > /dev/null 2>&1; then
  sudo apt-get install cpufrequtils -y
fi

# Not all kernels expose powersave/schedutil. Detect what's actually available
# and fall back to the closest governor instead of aborting.
available_governors=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors 2>/dev/null)

pick_governor() {
  # $1 = desired mode: "performance" or "powersave"
  # Echo the best available governor for that mode.
  if [ "$1" = "performance" ]; then
    for g in performance schedutil userspace; do
      echo "$available_governors" | grep -qw "$g" && { echo "$g"; return 0; }
    done
  else
    for g in powersave schedutil userspace; do
      echo "$available_governors" | grep -qw "$g" && { echo "$g"; return 0; }
    done
  fi
  echo "userspace"
}

if ! echo "$available_governors" | grep -qw "powersave"; then
  echo "Note: powersave governor not available on this CPU; powersave mode will use schedutil instead."
fi
if ! echo "$available_governors" | grep -qw "performance"; then
  echo "Note: performance governor not available on this CPU; performance mode will use schedutil instead."
fi


# To enable userspace governor ()
if ! cpufreq-info | grep "userspace" > /dev/null 2>&1; then
  echo "Warning: userspace governor not found. Enabling userspace governor to allow the script to set the CPU frequency."
  echo passive | sudo tee /sys/devices/system/cpu/intel_pstate/status
  cpufreq-info | grep "available cpufreq governors" | uniq
fi


set_governor() {
  governor=$1
  echo "Setting CPU governor to $governor"
  sudo cpufreq-set -r -g "$governor" 2>/dev/null || true

  # Verify each policy actually switched; a single straggler (e.g. a slow
  # policy or a governor the driver only applies lazily) is not a failure.
  local i g all_set
  for i in 1 2 3; do
    all_set=1
    for g in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
      [ "$(cat "$g" 2>/dev/null)" = "$governor" ] || { all_set=0; break; }
    done
    [ $all_set -eq 1 ] && return 0
    sleep 0.2
  done

  # Fall back to writing the governor directly for any policy that still
  # does not match. This is a normal path on some intel_cpufreq systems.
  echo "$governor" | sudo tee /sys/devices/system/cpu/cpufreq/policy*/scaling_governor >/dev/null
}

is_governor_equal() {
  governor=$1
  for g in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
    [ "$(cat "$g" 2>/dev/null)" != "$governor" ] && return 0
  done
  return 1
}

set_max_scaling_freq () {
  # Set the CPU frequency to the specified value in Mhz
  echo "Setting CPU frequency to $1 Mhz"
  
  # Set the CPU governor to userspace
  set_governor userspace

  # Convert to khz
  khz=$(echo "$1 * 1000" | bc)

  if [ $khz -lt 1000 ]; then
    echo "Error: Internal error - Invalid frequency"
    exit 1
  fi
  
  echo $khz | sudo tee /sys/devices/system/cpu/cpufreq/policy*/scaling_max_freq

}

parse_frequency_str_to_mhz() {
  max_frequency=$1

  if echo "$max_frequency" | grep -q "GHz"; then
    mhz=$(echo "$max_frequency" | awk '{if ($2 == "GHz") print $1 * 1000; else print $1}')
  elif echo "$max_frequency" | grep -q "MHz"; then
    mhz=$(echo "$max_frequency" | awk '{print $1}')
  else
    echo "0"
    exit 1
  fi

  # Convert to integer (remove decimal point)
  mhz=$(echo $mhz | awk -F. '{print $1}')

  echo $mhz
}

select_performance() {
  echo "Performance mode selected - Setting CPU frequency to hardware limit"

  # extract all upper hardware limits
  hardware_limit_max=$(cpufreq-info | grep "hardware limits" | sed -n 's/.*- \([0-9]\+\.[0-9]\+ \(MHz\|GHz\)\).*/\1/p')

  echo "Upper hardware limits detected:"
  echo "$hardware_limit_max"

  if [ -z "$hardware_limit_max" ]; then
    echo "Error: Hardware limits not found"
    exit 1
  fi

  # convert all to MHz and find the maximum
  mhz=$(echo "$hardware_limit_max" | while read f; do parse_frequency_str_to_mhz "$f"; done | sort -nr | head -n1)

  if [ "$mhz" -eq 0 ]; then
    echo "Error: Internal error - Invalid frequency. Failed to parse"
    exit 1
  fi

  set_max_scaling_freq "$mhz"

  echo "Restoring CPU governor to performance"
  set_governor "$(pick_governor performance)"
}


select_powersave() {
  # First first set the user space frequency to the lowest possible
  echo "Powersave mode selected - Setting CPU frequency to lowest possible"

  # get hardware limits
  # Eg parse "  hardware limits: 800 MHz - 5.00 GHz" to get 800 MHz
  hardware_limit_min=$(cpufreq-info | grep "hardware limits" | sed -n 's/.*hardware limits: \([0-9.]*\) \(GHz\|MHz\).*/\1 \2/p')
  echo "Lower hardware limits detected:"
  echo "$hardware_limit_min" | uniq

  if [ -z "$hardware_limit_min" ]; then
    echo "Error: Hardware limits not found"
    exit 1
  fi

  # $hardware_limit_min is a list of frequencies
  min_frequency=$(echo "$hardware_limit_min" | head -n 1)

  mhz=$(parse_frequency_str_to_mhz "$min_frequency")

  user_mhz=$(get_config_min_cpu)
  if [ -n "$user_mhz" ]; then
    echo "User-defined minimum CPU frequency detected: $user_mhz MHz"
    if [ $user_mhz -gt $mhz ]; then
      echo "Using user-defined minimum CPU frequency: $user_mhz MHz"
      mhz=$user_mhz
    fi
  fi

  if [ $mhz -eq 0 ]; then
    echo "Error: Internal error - Invalid frequency. Failed to parse $min_frequency"
    exit 1
  fi

  set_max_scaling_freq $mhz

  # Set the CPU governor to powersave
  echo "Setting CPU governor to powersave"
  set_governor "$(pick_governor powersave)"
}

select_auto() {
  echo "Automatically setting CPU governor based on power mode"

  if [ "$battery_mode" = "Discharging" ]; then
    # Set the CPU governor to powersave
    echo "Battery mode detected - Setting CPU governor to powersave"
    select_powersave
  else
    # Set the CPU governor to performance

    # if interactive shell, and userspace governor is selected, then ask for confirmation, otherwise abort
    if ! is_governor_equal userspace; then
      if [ $is_interactive_shell -eq 1 ]; then
        # interactive shell
        echo "Warning: The script is about to unset the current CPU 'userspace' governor. This may cause the CPU to run at the maximum frequency. Continue? [y/n]"
        read -r response
        if [ "$response" != "y" ]; then
          echo "Aborted"
          exit 0
        fi
      else
        echo "Warning: The CPU governor is set to 'userspace'. Aborting."
        exit 0
      fi
    fi

    echo "AC power detected - Setting CPU governor to performance"
    select_performance
  fi
}

# ========================
# TUI Interactive Mode
# ========================

tui_mode() {
  has_fzf=0
  command -v fzf >/dev/null 2>&1 && has_fzf=1

  refresh_status() {
    current_governor=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null || echo "unknown")

    # Cores can have different configured max frequencies; show the min-max
    # of the actual cap (scaling_max_freq), not the noisy instantaneous value.
    local freqs freq_min freq_max
    freqs=$(cat /sys/devices/system/cpu/cpufreq/policy*/scaling_max_freq 2>/dev/null | awk '{print int($1/1000)}')
    if [ -n "$freqs" ]; then
      freq_min=$(echo "$freqs" | sort -n | head -1)
      freq_max=$(echo "$freqs" | sort -n | tail -1)
      if [ "$freq_min" = "$freq_max" ]; then
        current_freq="${freq_min} MHz"
      else
        current_freq="${freq_min}-${freq_max} MHz"
      fi
    else
      current_freq="unknown"
    fi

    hardware_limit_max=$(cpufreq-info | grep "hardware limits" | sed -n 's/.*- \([0-9]\+\.[0-9]\+ \(MHz\|GHz\)\).*/\1/p' | head -1)
    hardware_limit_min=$(cpufreq-info | grep "hardware limits" | sed -n 's/.*hardware limits: \([0-9.]*\) \(GHz\|MHz\).*/\1 \2/p' | head -1)
    status_header="Current: ${battery_mode} | Governor: ${current_governor} | Freq: ${current_freq} | Range: ${hardware_limit_min} - ${hardware_limit_max}"
  }

  tui_pick() {
    local prompt=$1; shift
    if [ $has_fzf -eq 1 ]; then
      printf '%s\n' "$@" | fzf --prompt="$prompt" --height=40% --reverse
    else
      local i=1
      printf '\n%s\n' "$prompt"
      for opt in "$@"; do
        printf '  %d) %s\n' "$i" "$opt"
        i=$((i+1))
      done
      printf '> '
      local n
      read -r n
      [ "$n" -ge 1 ] 2>/dev/null && [ "$n" -le "$#" ] || return 1
      eval "echo \"\${$n}\""
    fi
  }

  while true; do
    refresh_status

    menu_items=(
      "Auto                 - Pick based on AC/battery"
      "Performance mode     - Max CPU frequency (-p)"
      "Powersave mode       - Min CPU frequency (-s)"
      "Manual frequency     - Pick specific frequency (-m)"
      "Set min config       - Minimum CPU for powersave mode"
      "Install service      - Auto-switch on AC/battery changes (-i)"
      "Uninstall service    - Remove service and udev rules (-u)"
      "Refresh status       - Reload current status"
      "Exit                 - Quit this menu"
    )

    if [ $has_fzf -eq 1 ]; then
      choice=$(printf '%s\n\n%s\n' "$status_header" "$(printf '%s\n' "${menu_items[@]}")" |
        fzf --ansi --prompt='> ' --height=60% --reverse \
            --header-lines=2 --color=header:bold:green)
    else
      printf '\n%s\n\n' "$status_header"
      local i=1
      for item in "${menu_items[@]}"; do
        printf '  %d) %s\n' "$i" "$item"
        i=$((i+1))
      done
      printf '> '
      local n
      read -r n
      [ "$n" -ge 1 ] 2>/dev/null && [ "$n" -le "${#menu_items[@]}" ] || continue
      eval "choice=\"\${menu_items[$((n-1))]}\""
    fi

    action=$(echo "$choice" | awk '{print $1}')

    case "$action" in
      "Auto")
        select_auto
        echo "Press Enter to continue..."
        read -r
        ;;
      "Performance")
        select_performance
        echo "Press Enter to continue..."
        read -r
        ;;
      "Powersave")
        select_powersave
        echo "Press Enter to continue..."
        read -r
        ;;
      "Manual")
        available_freqs=$(cpufreq-info | grep "available freq steps" | sed 's/.*: //' | tr ',' '\n' | sed 's/^ *//')
        if [ -z "$available_freqs" ]; then
          min_mhz=$(parse_frequency_str_to_mhz "$hardware_limit_min")
          max_mhz=$(parse_frequency_str_to_mhz "$hardware_limit_max")
          available_freqs=$(seq $min_mhz 100 $max_mhz | awk '{print $1 " MHz"}')
        fi

        freq_choice=$(tui_pick 'Frequency> ' $available_freqs)
        if [ -n "$freq_choice" ]; then
          freq_mhz=$(parse_frequency_str_to_mhz "$freq_choice")
          if [ "$freq_mhz" -gt 0 ]; then
            set_governor userspace
            set_max_scaling_freq "$freq_mhz"
            echo "Press Enter to continue..."
            read -r
          else
            echo "Error: Invalid frequency selected"
            sleep 2
          fi
        fi
        ;;
      "Set")
        min_mhz=$(parse_frequency_str_to_mhz "$hardware_limit_min")
        max_mhz=$(parse_frequency_str_to_mhz "$hardware_limit_max")
        echo "Enter minimum CPU frequency for powersave mode (${min_mhz}-${max_mhz} MHz):"
        printf '> '
        read -r user_min
        if [[ "$user_min" =~ ^[0-9]+$ ]] && [ "$user_min" -ge "$min_mhz" ] && [ "$user_min" -le "$max_mhz" ]; then
          set_config_min_cpu "$user_min"
          echo "✓ Set minimum CPU to ${user_min} MHz"
        else
          echo "✗ Invalid value"
        fi
        echo "Press Enter to continue..."
        read -r
        ;;
      "Install")
        install
        ;;
      "Uninstall")
        uninstall
        echo "Press Enter to continue..."
        read -r
        ;;
      "Refresh")
        refresh_status
        ;;
      "Exit"|*)
        exit 0
        ;;
    esac
  done
}

if [ "$1" = "-t" ] || [ "$1" = "--tui" ]; then
  tui_mode
fi

if [ $set_frequency -ne 0 ]; then
  # select userspace governor
  set_governor userspace
  echo "Setting CPU governor to userspace"
  set_max_scaling_freq $set_frequency

  # https://askubuntu.com/questions/1529885/missing-cpu-scaling-governors
  # https://www.linuxquestions.org/questions/slackware-14/locking-all-cpu%27s-to-their-maximum-frequency-4175607506/?__cf_chl_tk=e03Wgl9HbhjSjVtKWZ3m6NuleczCmPMrq8JTO7DqM8w-1738663094-1.0.1.1-YO980BksCbmf9D2835JckKVYo3fNhIL9e2rPPDS2naQ
  # https://askubuntu.com/questions/1482295/cpufreq-set-not-taking-effect-on-fixing-cpu-frequency-on-ubuntu-20

elif [ $forced_performance -eq 1 ]; then
  # Set the CPU governor to performance
  echo "Forcing performance mode"
  select_performance
elif [ $forced_powersave -eq 1 ]; then
  # Set the CPU governor to powersave
  echo "Forcing powersave mode"
  select_powersave
else
  select_auto
fi

# print current governor (collapse repeated output)
cpufreq-info | grep "current policy" | uniq
