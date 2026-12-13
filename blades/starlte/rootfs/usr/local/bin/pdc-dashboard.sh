#!/bin/sh
# PhoneDataCenter read-only console dashboard for postmarketOS/OpenRC.
# Designed to run on tty1 via BusyBox init; tty2-tty6 remain login consoles.

export TERM="${TERM:-linux}"

cleanup() {
    printf '\033[0m\033[?25h\n'
    exit 0
}
trap cleanup INT TERM HUP

service_status() {
    if rc-service "$1" status >/dev/null 2>&1; then
        printf '  %-22s \033[32mUP\033[0m\n' "$1"
    else
        printf '  %-22s \033[31mDOWN\033[0m\n' "$1"
    fi
}

redis_status() {
    port="$1"
    reply=$(timeout 1 redis-cli -h 127.0.0.1 -p "$port" ping 2>/dev/null)
    case "$reply" in
        PONG) status='\033[32mUP\033[0m' ;;
        *NOAUTH*|*NOPERM*) status='\033[33mAUTH REQUIRED\033[0m' ;;
        *) status='\033[31mDOWN\033[0m' ;;
    esac
    printf '  Redis %-17s %b\n' "$port" "$status"
}

printf '\033[?25l'
while :; do
    printf '\033[2J\033[H'
    printf '\033[1;36mPHONE DATACENTER  /  SAMSUNG GALAXY S9\033[0m\n'
    printf 'postmarketOS  |  Exynos 9810  |  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf '%s\n' '--------------------------------------------------'

    printf '\n\033[1mSYSTEM\033[0m\n'
    printf '  Uptime:       %s\n' "$(uptime)"
    printf '  Load (1/5/15m): '
    cut -d ' ' -f 1-3 /proc/loadavg
    awk '/MemTotal:/ { total=$2 } /MemAvailable:/ { available=$2 }
         END { if (total>0) printf "  RAM used:     %.0f / %.0f MiB\n", (total-available)/1024, total/1024 }' /proc/meminfo

    printf '\n\033[1mNETWORK\033[0m\n'
    ip -4 -br address show wlan0 2>/dev/null | sed 's/^/  /'
    ip -4 -br address show ncm0 2>/dev/null | sed 's/^/  /'

    printf '\n\033[1mSERVICES\033[0m\n'
    service_status dropbear
    service_status pdc-wifi
    service_status pdc-wifi-dhcp
    for redis_port in 6379 6380 6381 6382 6383; do
        redis_status "$redis_port"
    done

    printf '\n\033[1mTHERMAL SENSORS\033[0m\n'
    shown=0
    for sensor in /sys/class/thermal/thermal_zone*; do
        [ -r "$sensor/temp" ] || continue
        reading=$(cat "$sensor/temp" 2>/dev/null)
        case "$reading" in ''|*[!0-9-]*) continue ;; esac
        sensor_name=$(cat "$sensor/type" 2>/dev/null)
        [ -n "$sensor_name" ] || sensor_name="${sensor##*/}"
        awk -v name="$sensor_name" -v raw="$reading" 'BEGIN {
            if (raw > 1000 || raw < -1000) raw /= 1000;
            printf "  %-22s %6.1f C\n", name, raw
        }'
        shown=$((shown + 1))
        [ "$shown" -ge 8 ] && break
    done
    [ "$shown" -gt 0 ] || printf '  No thermal zones exposed by this kernel.\n'

    if [ -r /sys/class/power_supply/battery/capacity ]; then
        printf '\n  Battery: %s%%\n' "$(cat /sys/class/power_supply/battery/capacity)"
    fi
    printf '\n%s\n' 'Refresh: 2s  |  SSH remains enabled  |  tty2-tty6: login'
    /usr/local/bin/fb-refresh
    sleep 0.5
done
