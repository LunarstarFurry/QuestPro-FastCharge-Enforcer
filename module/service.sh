#!/system/bin/sh
MODDIR=${0%/*}
LOG="$MODDIR/service.log"
CONF="$MODDIR/mode.conf"
BMS_NODE="/sys/class/power_supply/bms/charge_profile"
PD_DIR="/sys/class/usbpd/usbpd0"
FCC_NODE="/sys/class/power_supply/main/force_main_fcc"
PARALLEL_NODE="/sys/class/power_supply/battery/parallel_disable"
SUSPEND_NODE="/sys/class/power_supply/battery/input_suspend"
CAP_NODE="/sys/class/power_supply/battery/capacity"
USB_ONLINE="/sys/class/power_supply/usb/online"
DC_PRESENT="/sys/class/power_supply/dc/present"
LED_RED="/sys/class/leds/red/brightness"
LED_GREEN="/sys/class/leds/green/brightness"
LED_BLUE="/sys/class/leds/blue/brightness"

# Dim ambient green brightness (sweet spot for nightstand/dark room)
GREEN_BRIGHTNESS=15

# Thermal-safe fast charge current limit (3.0A prevents JEITA 45°C thermal tripping & pulsing LED)
FAST_FCC=3000000

log_msg() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG"
}

# Wait for boot completion
until [ "$(getprop sys.boot_completed)" = "1" ]; do
    sleep 2
done

# Wait for hardware daemons to stabilize
sleep 5

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Quest Pro Fast Charge Enforcer Daemon v1.6.0 started" > "$LOG"

# Clean up any stale httpd state left over from before a reboot
if ! pgrep -f "[h]ttpd.*-p .*8765" >/dev/null 2>&1; then
    rm -f "$MODDIR/httpd.pid" "$MODDIR/httpd.start" /dev/.qpro_history.csv 2>/dev/null
fi

# Auto-start Web Dashboard on boot if enabled in mode.conf
_boot_web=0
[ -f "$CONF" ] && _boot_web=$(sed -n 's/^WEB_ON_BOOT=//p' "$CONF" 2>/dev/null | head -n 1)
if [ "$_boot_web" = "1" ] && ! pgrep -f "[h]ttpd.*-p .*8765" >/dev/null 2>&1; then
    sh "$MODDIR/action.sh" web-on >/dev/null 2>&1 &
    log_msg "Auto-started Web Dashboard on boot (WEB_ON_BOOT=1)"
fi

# Migration: restore write permission on Singularity's charge_limit.sh if locked read-only
SING_SCRIPT="/data/user/0/com.lumi.singularity/files/charge_limit.sh"
if [ -f "$SING_SCRIPT" ]; then
    chmod u+w "$SING_SCRIPT" 2>/dev/null
fi

# Helper to find which PDO is 9000 mV (9V)
get_9v_pdo() {
    target=""
    if [ -f "$PD_DIR/pdo_h" ]; then
        while IFS= read -r line; do
            case "$line" in
                "PDO "*) curr="${line#PDO }" ;;
                *"Voltage:9000"*) target="$curr"; break ;;
            esac
        done < "$PD_DIR/pdo_h"
    fi
    echo "$target"
}

# Helper to get currently requested PDO index from RDO
get_active_pdo() {
    active=""
    if [ -f "$PD_DIR/rdo_h" ]; then
        while IFS= read -r line; do
            case "$line" in
                *"Obj Pos:"*)
                    pos="${line#*Obj Pos:}"
                    active="${pos%% *}"
                    break
                    ;;
            esac
        done < "$PD_DIR/rdo_h"
    fi
    echo "$active"
}

STATE=""
CURRENT_FLOAT_FCC=0
LED_OVERRIDDEN=0
HIST_FILE="/dev/.qpro_history.csv"
HIST_TICK=0
HIST_LINES=0

# Resolve awk for optional RAM history logging while WebUI is active
AWK="awk"
if ! command -v awk >/dev/null 2>&1; then
    for b in "$(magisk --path 2>/dev/null)/.magisk/busybox/busybox" /debug_ramdisk/.magisk/busybox/busybox /sbin/.magisk/busybox/busybox; do
        if [ -x "$b" ]; then
            AWK="$b awk"
            break
        fi
    done
fi

# Daemon loop
while true; do
    # Check if disabled or removed in Magisk
    if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
        log_msg "Module disabled or removed; restoring defaults and exiting."
        pkill -f "httpd.*-p .*8765" 2>/dev/null
        chmod 644 "$BMS_NODE" 2>/dev/null
        echo 0 > "$PARALLEL_NODE" 2>/dev/null
        echo 4800000 > "$FCC_NODE" 2>/dev/null
        exit 0
    fi

    # 1. Enforce BMS charge_profile 0 (prevent headset-worn throttling)
    if [ -e "$BMS_NODE" ]; then
        val=$(cat "$BMS_NODE" 2>/dev/null)
        if [ "$val" != "0" ]; then
            chmod 644 "$BMS_NODE" 2>/dev/null
            echo 0 > "$BMS_NODE" 2>/dev/null
            chmod 444 "$BMS_NODE" 2>/dev/null
            log_msg "BMS charge_profile reset to 0 (was $val)"
        fi
    fi

    # 2. Read mode, charge limit, LED mode, RAM history retention, and WebUI timeout
    MODE="FORCE_9V"
    LIMIT=80
    LED_MODE="AUTO"
    HIST_HOURS=2
    WEB_TIMEOUT=30
    if [ -f "$CONF" ]; then
        . "$CONF"
    fi
    [ -z "$HIST_HOURS" ] && HIST_HOURS=2
    [ -z "$WEB_TIMEOUT" ] && WEB_TIMEOUT=30

    if [ "$MODE" = "FORCE_9V" ]; then
        # Ensure PPS is disabled in memory
        if [ "$(getprop persist.vendor.pps.disallowed)" != "1" ]; then
            resetprop -n persist.vendor.pps.disallowed 1
        fi

        # Check if USB-PD contract is active
        contract=$(cat "$PD_DIR/contract" 2>/dev/null)
        if [ "$contract" = "explicit" ]; then
            target=$(get_9v_pdo)
            active=$(get_active_pdo)
            src_id=$(cat "$PD_DIR/src_cap_id" 2>/dev/null)

            if [ -n "$target" ] && [ -n "$src_id" ] && [ "$active" != "$target" ]; then
                echo "$src_id $target" > "$PD_DIR/select_pdo" 2>/dev/null
                log_msg "Auto-forced 9V PDO ($target) with src_id $src_id (was PDO $active)"
            fi
        fi
    else
        # PPS mode: allow dynamic PPS in memory
        if [ "$(getprop persist.vendor.pps.disallowed)" != "0" ]; then
            resetprop -n persist.vendor.pps.disallowed 0
        fi
    fi

    # 3. Always protect against input_suspend killing the power bank or dock
    pkill -f "charge_limit.sh" 2>/dev/null
    if [ -e "$SUSPEND_NODE" ]; then
        if [ "$(cat "$SUSPEND_NODE" 2>/dev/null)" = "1" ]; then
            echo 0 > "$SUSPEND_NODE" 2>/dev/null
            log_msg "Guarded USB input_suspend (reset 1 -> 0 to protect power bank keepalive)"
        fi
    fi

    # 4. Smart Float Bypass Management (60-100% Lock, or 0 = OFF / 9V-only mode)
    TARGET="$LIMIT"
    [ -z "$TARGET" ] && TARGET=80
    LOW=$((TARGET - 4))

    cap=$(cat "$CAP_NODE" 2>/dev/null)
    if [ -n "$cap" ]; then
        if [ "$TARGET" = "0" ]; then
            if [ "$STATE" != "STOCK_9V" ]; then
                echo 0 > "$PARALLEL_NODE" 2>/dev/null
                echo 4800000 > "$FCC_NODE" 2>/dev/null
                STATE="STOCK_9V"
                CURRENT_FLOAT_FCC=0
                log_msg "Charge limit OFF (9V-only mode): Restored stock charging (Aux on, 4.8A)"
            fi
        elif [ "$cap" -ge "$TARGET" ]; then
            # Optimal float clamp:
            # On dock: 50mA at TARGET, switch to 0mA at TARGET+2 (2% hysteresis avoids 80<->81% chatter)
            # On USB (power banks): 100mA clamp ensures power bank stays awake
            FLOAT_FCC=100000
            if [ "$(cat "$DC_PRESENT" 2>/dev/null)" = "1" ]; then
                if [ "$cap" -ge $((TARGET + 2)) ]; then
                    FLOAT_FCC=0
                elif [ "$cap" -le "$TARGET" ]; then
                    FLOAT_FCC=50000
                elif [ "$CURRENT_FLOAT_FCC" = "0" ]; then
                    FLOAT_FCC=0
                else
                    FLOAT_FCC=50000
                fi
            fi

            if [ "$STATE" != "FLOAT_BYPASS" ] || [ "$CURRENT_FLOAT_FCC" != "$FLOAT_FCC" ]; then
                # Engage dual-charger float bypass:
                # Aux booster off, primary PMIC clamped to float current
                echo 1 > "$PARALLEL_NODE" 2>/dev/null
                echo "$FLOAT_FCC" > "$FCC_NODE" 2>/dev/null
                echo 0 > "$SUSPEND_NODE" 2>/dev/null
                STATE="FLOAT_BYPASS"
                CURRENT_FLOAT_FCC="$FLOAT_FCC"
                log_msg "Target reached ($cap% >= $TARGET%): Engaged Float Bypass (Aux off, $((FLOAT_FCC/1000))mA float lock)"
            fi
        elif [ "$STATE" = "FLOAT_BYPASS" ] && [ "$cap" -gt "$LOW" ]; then
            # Micro-float in hysteresis band:
            # On USB while worn, 150mA (+25mA) gently nudges back to TARGET without 3A fast-charge cycles
            FLOAT_FCC=100000
            if [ "$(cat "$DC_PRESENT" 2>/dev/null)" = "1" ]; then
                FLOAT_FCC=50000
            elif [ "$(getprop sys.hmt.mounted 2>/dev/null)" = "1" ]; then
                FLOAT_FCC=150000
            fi

            if [ "$CURRENT_FLOAT_FCC" != "$FLOAT_FCC" ]; then
                echo "$FLOAT_FCC" > "$FCC_NODE" 2>/dev/null
                CURRENT_FLOAT_FCC="$FLOAT_FCC"
                log_msg "Micro-float adjust ($cap% in hysteresis): Set $((FLOAT_FCC/1000))mA float lock"
            fi
        else
            if [ "$STATE" != "FAST_CHARGE" ] || [ "$(cat "$FCC_NODE" 2>/dev/null)" != "$FAST_FCC" ]; then
                # Re-engage fast charging (thermal-safe 3.0A limit)
                echo 0 > "$PARALLEL_NODE" 2>/dev/null
                echo "$FAST_FCC" > "$FCC_NODE" 2>/dev/null
                STATE="FAST_CHARGE"
                CURRENT_FLOAT_FCC=0
                log_msg "Fast charge active ($cap% < $TARGET%): Restored Fast Charging (Aux on, $((FAST_FCC/1000000)).$(((FAST_FCC%1000000)/100000))A thermal-safe limit)"
            fi
        fi

        # 5. Charging Indicator Management (Dynamic Dim Green LED: TARGET-5%, or 90% when TARGET=100%)
        # Yield LED control if LIMIT=0 (9V-only), LED_MODE=OFF, or Singularity custom/power/rgb LED script is running
        if [ "$TARGET" = "0" ] || [ "$LED_MODE" = "OFF" ]; then
            if [ "$LED_OVERRIDDEN" = "1" ]; then
                echo 0 > "$LED_GREEN" 2>/dev/null
                LED_OVERRIDDEN=0
            fi
        elif pgrep -f "[c]ustom_led" >/dev/null 2>&1 || pgrep -f "[p]ower_led" >/dev/null 2>&1 || pgrep -f "[r]gb_led" >/dev/null 2>&1; then
            LED_OVERRIDDEN=0
        else
            LED_TARGET=$((TARGET - 5))
            [ "$TARGET" -ge 100 ] && LED_TARGET=$((TARGET - 10))
            [ "$LED_TARGET" -lt 0 ] && LED_TARGET=0

            is_charging=0
            [ "$(cat "$USB_ONLINE" 2>/dev/null)" = "1" ] && is_charging=1
            [ "$(cat "$DC_PRESENT" 2>/dev/null)" = "1" ] && is_charging=1

            if [ "$is_charging" = "1" ]; then
                if [ "$cap" -ge "$LED_TARGET" ]; then
                    # Show soft dim Green LED when charging and >= LED_TARGET
                    echo 0 > "$LED_RED" 2>/dev/null
                    echo "$GREEN_BRIGHTNESS" > "$LED_GREEN" 2>/dev/null
                    echo 0 > "$LED_BLUE" 2>/dev/null
                    LED_OVERRIDDEN=1
                elif [ "$LED_OVERRIDDEN" = "1" ]; then
                    # Battery dropped below LED_TARGET while charging; clear green override
                    echo 0 > "$LED_GREEN" 2>/dev/null
                    LED_OVERRIDDEN=0
                fi
            elif [ "$LED_OVERRIDDEN" = "1" ]; then
                # Headset unplugged / removed from dock; extinguish override cleanly
                echo 0 > "$LED_RED" 2>/dev/null
                echo 0 > "$LED_GREEN" 2>/dev/null
                echo 0 > "$LED_BLUE" 2>/dev/null
                LED_OVERRIDDEN=0
            fi
        fi
    fi

    # 6. Web Dashboard Restart / Auto-Stop Timeout & RAM-only session history
    if [ -f "$MODDIR/httpd.restart" ]; then
        rm -f "$MODDIR/httpd.restart"
        pkill -9 -f "httpd.*-p .*8765" 2>/dev/null
        sleep 1
        sh "$MODDIR/action.sh" web-on >/dev/null 2>&1
        log_msg "Restarted Web Dashboard after bind address change"
    fi

    if [ -f "$MODDIR/httpd.pid" ]; then
        if [ "$WEB_TIMEOUT" -gt 0 ] 2>/dev/null && [ -f "$MODDIR/httpd.start" ]; then
            _now=$(date +%s)
            _start=$(cat "$MODDIR/httpd.start" 2>/dev/null)
            if [ -n "$_start" ] && [ $((_now - _start)) -ge $((WEB_TIMEOUT * 60)) ]; then
                pkill -f "httpd.*-p .*8765" 2>/dev/null
                rm -f "$MODDIR/httpd.pid" "$MODDIR/httpd.start" "$HIST_FILE"
                sed -i "s#^description=.*#description=[Mode: ${MODE} | Limit: ${TARGET}%] Thermal-safe 3.0A fast charge and float lock. Tap Action to toggle Web Dashboard (:8765).#" "$MODDIR/module.prop" 2>/dev/null
                log_msg "Web Dashboard auto-stopped after ${WEB_TIMEOUT}m timeout"
            fi
        fi
    fi

    if [ -f "$MODDIR/httpd.pid" ]; then
        HIST_TICK=$((HIST_TICK + 1))
        if [ "$HIST_TICK" -ge 5 ]; then
            HIST_TICK=0
            _t=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
            _bv=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)
            _bi=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
            _uv=$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null)
            _ui=$(cat /sys/class/power_supply/usb/input_current_now 2>/dev/null)
            _fcc=$(cat "$FCC_NODE" 2>/dev/null)
            _pd=$(cat "$PARALLEL_NODE" 2>/dev/null)
            _byp=0
            [ "$_pd" = "1" ] && [ -n "$_fcc" ] && [ "$_fcc" -le 150000 ] && _byp=1
            $AWK -v ts="$(date '+%Y-%m-%d %H:%M:%S')" -v soc="${cap:-0}" -v t="${_t:-0}" \
                -v bv="${_bv:-0}" -v bi="${_bi:-0}" -v uv="${_uv:-0}" -v ui="${_ui:-0}" \
                -v fcc="${_fcc:-0}" -v pd="${_pd:-0}" -v mode="$MODE" -v lim="$TARGET" -v byp="$_byp" \
                'BEGIN { printf "%s,%d,%.1f,%.3f,%.1f,%.2f,%.2f,%.2f,%.2f,%.0f,%d,%s,%d,%d\n", ts, soc, t/10.0, bv/1e6, bi/1e3, (bv/1e6)*(bi/1e6), uv/1e6, ui/1e6, (uv/1e6)*(ui/1e6), fcc/1e3, pd, mode, lim, byp }' \
                >> "$HIST_FILE" 2>/dev/null
            HIST_LINES=$((HIST_LINES + 1))
            HIST_MAX=$((HIST_HOURS * 360))
            [ "$HIST_MAX" -lt 60 ] && HIST_MAX=360
            if [ "$HIST_LINES" -ge $((HIST_MAX + 60)) ]; then
                tail -n "$HIST_MAX" "$HIST_FILE" > "${HIST_FILE}.tmp" 2>/dev/null && mv "${HIST_FILE}.tmp" "$HIST_FILE" 2>/dev/null
                HIST_LINES="$HIST_MAX"
            fi
        fi
    fi

    sleep 2
done
