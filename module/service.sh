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

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Quest Pro Fast Charge Enforcer Daemon v1.4.0 started" > "$LOG"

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

# Daemon loop
while true; do
    # Check if disabled or removed in Magisk
    if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
        log_msg "Module disabled or removed; restoring defaults and exiting."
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

    # 2. Read mode & charge limit (defaults: FORCE_9V, 80%)
    MODE="FORCE_9V"
    LIMIT=80
    if [ -f "$CONF" ]; then
        . "$CONF"
    fi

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

    # 4. Smart Float Bypass Management (80% or 100% Lock from mode.conf)
    TARGET="$LIMIT"
    [ -z "$TARGET" ] && TARGET=80
    LOW=$((TARGET - 4))

    cap=$(cat "$CAP_NODE" 2>/dev/null)
    if [ -n "$cap" ]; then
        if [ "$cap" -ge "$TARGET" ]; then
            # Optimal float clamp:
            # On dock (deep sleep ~40mA): 50mA clamp balances sleep draw perfectly (net +-2mA, ~0% drift)
            # On USB (power banks): 100mA clamp ensures power bank stays awake
            FLOAT_FCC=100000
            [ "$(cat "$DC_PRESENT" 2>/dev/null)" = "1" ] && FLOAT_FCC=50000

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
            # Stay in float bypass until discharge falls below hysteresis threshold
            :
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
        # Yield LED control if Singularity custom/power/rgb LED script is running
        if pgrep -f "custom_led" >/dev/null 2>&1 || pgrep -f "power_led" >/dev/null 2>&1 || pgrep -f "rgb_led" >/dev/null 2>&1; then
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

    sleep 2
done
