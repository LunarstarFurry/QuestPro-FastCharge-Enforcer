#!/system/bin/sh
MODDIR=$(cd "${0%/*}" && pwd)
CONF="$MODDIR/mode.conf"
PROP="$MODDIR/module.prop"
WEBDIR="$MODDIR/web"
PORT=8765
PD_DIR="/sys/class/usbpd/usbpd0"
BMS_NODE="/sys/class/power_supply/bms/charge_profile"
FCC_NODE="/sys/class/power_supply/main/force_main_fcc"
PARALLEL_NODE="/sys/class/power_supply/battery/parallel_disable"

find_busybox() {
    for b in "$(magisk --path 2>/dev/null)/.magisk/busybox/busybox" /debug_ramdisk/.magisk/busybox/busybox /sbin/.magisk/busybox/busybox /data/adb/magisk/busybox; do
        if [ -x "$b" ] && "$b" --list >/dev/null 2>&1; then
            echo "$b"
            return 0
        fi
    done
    command -v busybox 2>/dev/null
}

is_httpd_running() {
    pgrep -f "[h]ttpd.*-p .*${PORT}" >/dev/null 2>&1
}

MODE="FORCE_9V"
LIMIT=80
LED_MODE="AUTO"
HIST_HOURS=2
WEB_TIMEOUT=30
WEB_BIND="0.0.0.0"
WEB_ON_BOOT=0
[ -f "$CONF" ] && . "$CONF"
[ -z "$MODE" ] && MODE="FORCE_9V"
[ -z "$LIMIT" ] && LIMIT=80
[ -z "$LED_MODE" ] && LED_MODE="AUTO"
[ -z "$HIST_HOURS" ] && HIST_HOURS=2
[ -z "$WEB_TIMEOUT" ] && WEB_TIMEOUT=30
[ -z "$WEB_BIND" ] && WEB_BIND="0.0.0.0"
[ -z "$WEB_ON_BOOT" ] && WEB_ON_BOOT=0

IP=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -n 1)

start_web() {
    open_browser="$1"
    if is_httpd_running; then
        echo "Web Dashboard is ALREADY RUNNING!"
        echo "  Headset : http://127.0.0.1:${PORT}"
        [ -n "$IP" ] && echo "  LAN     : http://${IP}:${PORT}"
        return 0
    fi

    BB=$(find_busybox)
    if [ -z "$BB" ]; then
        echo "[ERROR] Could not find Magisk busybox with httpd!"
        return 1
    fi

    chmod 755 "$WEBDIR/cgi-bin/api.sh" 2>/dev/null
    if [ "$WEB_BIND" = "127.0.0.1" ]; then
        "$BB" httpd -p "127.0.0.1:${PORT}" -h "$WEBDIR"
    else
        "$BB" httpd -p "$PORT" -h "$WEBDIR"
    fi
    sleep 1

    if is_httpd_running; then
        pgrep -f "[h]ttpd.*-p .*${PORT}" | head -n 1 > "$MODDIR/httpd.pid"
        date +%s > "$MODDIR/httpd.start"
        _lim_txt="${LIMIT}%"
        [ "$LIMIT" = "0" ] && _lim_txt="OFF"
        echo "Web Dashboard: [ STARTED ]"
        echo "  Headset : http://127.0.0.1:${PORT}"
        if [ "$WEB_BIND" = "127.0.0.1" ]; then
            echo "  Bind    : Local Only (127.0.0.1)"
            _url="http://127.0.0.1:${PORT}"
        else
            [ -n "$IP" ] && echo "  LAN     : http://${IP}:${PORT}"
            _url="http://${IP:-127.0.0.1}:${PORT}"
        fi
        if [ "$WEB_TIMEOUT" -gt 0 ] 2>/dev/null; then
            echo "  Timeout : Auto-stops after ${WEB_TIMEOUT} min (configurable in WebUI)"
        else
            echo "  Timeout : Disabled (stays on until stopped)"
        fi
        echo "Tap Action again (or Stop on page) to shut it down."
        sed -i "s#^description=.*#description=[Mode: ${MODE} | Limit: ${_lim_txt} | WebUI: ${_url}] Tap Action to stop Web Dashboard.#" "$PROP" 2>/dev/null
        if [ "$open_browser" = "1" ]; then
            am start -a android.intent.action.VIEW -d "http://127.0.0.1:${PORT}" >/dev/null 2>&1 &
        fi
    else
        echo "[ERROR] Failed to start busybox httpd on port ${PORT}."
        return 1
    fi
}

stop_web() {
    pkill -f "httpd.*-p .*${PORT}" 2>/dev/null
    rm -f "$MODDIR/httpd.pid" "$MODDIR/httpd.start" /dev/.qpro_history.csv
    echo "Web Dashboard: [ STOPPED ]"
    echo "Zero background web overhead. Tap Action to start again."
    _lim_txt="${LIMIT}%"
    [ "$LIMIT" = "0" ] && _lim_txt="OFF"
    sed -i "s#^description=.*#description=[Mode: ${MODE} | Limit: ${_lim_txt}] Thermal-safe 3.0A fast charge and float lock. Tap Action to toggle Web Dashboard (:${PORT}).#" "$PROP" 2>/dev/null
}

echo "========================================="
echo "   Quest Pro Fast Charge Manager"
echo "========================================="

case "$1" in
    web-on)
        start_web 0
        ;;
    web-off)
        stop_web
        ;;
    status)
        if is_httpd_running; then
            echo "Web Dashboard : RUNNING (http://${IP:-127.0.0.1}:${PORT})"
        else
            echo "Web Dashboard : STOPPED"
        fi
        ;;
    off|OFF|0)
        LIMIT=0
        printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\nHIST_HOURS=%s\nWEB_TIMEOUT=%s\nWEB_BIND=%s\nWEB_ON_BOOT=%s\n" "$MODE" "$LIMIT" "$LED_MODE" "$HIST_HOURS" "$WEB_TIMEOUT" "$WEB_BIND" "$WEB_ON_BOOT" > "$CONF"
        echo "Updated Charge Limit -> OFF (9V-only mode, Mode: ${MODE})"
        ;;
    80|90|100)
        LIMIT="$1"
        printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\nHIST_HOURS=%s\nWEB_TIMEOUT=%s\nWEB_BIND=%s\nWEB_ON_BOOT=%s\n" "$MODE" "$LIMIT" "$LED_MODE" "$HIST_HOURS" "$WEB_TIMEOUT" "$WEB_BIND" "$WEB_ON_BOOT" > "$CONF"
        echo "Updated Charge Limit -> ${LIMIT}% (Mode: ${MODE})"
        ;;
    web-local)
        WEB_BIND="127.0.0.1"
        printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\nHIST_HOURS=%s\nWEB_TIMEOUT=%s\nWEB_BIND=%s\nWEB_ON_BOOT=%s\n" "$MODE" "$LIMIT" "$LED_MODE" "$HIST_HOURS" "$WEB_TIMEOUT" "$WEB_BIND" "$WEB_ON_BOOT" > "$CONF"
        stop_web >/dev/null
        start_web 0
        ;;
    web-lan)
        WEB_BIND="0.0.0.0"
        printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\nHIST_HOURS=%s\nWEB_TIMEOUT=%s\nWEB_BIND=%s\nWEB_ON_BOOT=%s\n" "$MODE" "$LIMIT" "$LED_MODE" "$HIST_HOURS" "$WEB_TIMEOUT" "$WEB_BIND" "$WEB_ON_BOOT" > "$CONF"
        stop_web >/dev/null
        start_web 0
        ;;
    9v|9V|force_9v|FORCE_9V)
        MODE="FORCE_9V"
        printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\n" "$MODE" "$LIMIT" "$LED_MODE" > "$CONF"
        resetprop -n persist.vendor.pps.disallowed 1 2>/dev/null
        echo "Updated Rail Mode -> FORCE 9V (Limit: ${LIMIT}%)"
        ;;
    pps|PPS)
        MODE="PPS"
        printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\n" "$MODE" "$LIMIT" "$LED_MODE" > "$CONF"
        resetprop -n persist.vendor.pps.disallowed 0 2>/dev/null
        echo "Updated Rail Mode -> PPS DYNAMIC (Limit: ${LIMIT}%)"
        ;;
    *)
        # Default Magisk Action tap: toggle Web Dashboard ON / OFF
        if is_httpd_running; then
            stop_web
        else
            start_web 1
        fi
        ;;
esac

# Re-assert BMS profile 0
chmod 644 "$BMS_NODE" 2>/dev/null
echo 0 > "$BMS_NODE" 2>/dev/null
chmod 444 "$BMS_NODE" 2>/dev/null

echo "-----------------------------------------"
echo " Live Telemetry:"
v=$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null)
i=$(cat /sys/class/power_supply/usb/input_current_now 2>/dev/null)
bv=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)
bi=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
t=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
fcc=$(cat "$FCC_NODE" 2>/dev/null)
p_dis=$(cat "$PARALLEL_NODE" 2>/dev/null)
hmt=$(getprop sys.hmt.mounted)
dc_pres=$(cat /sys/class/power_supply/dc/present 2>/dev/null)
usb_on=$(cat /sys/class/power_supply/usb/online 2>/dev/null)

echo " Mode / Limit : ${MODE} | ${LIMIT}% | LED: ${LED_MODE}"
echo " Battery Level: ${cap}% (${t:+$(($t/10)).$(($t%10))} °C)"
if [ "$dc_pres" = "1" ]; then
    echo " Power Source : CHARGING DOCK (Pogo Pins)"
elif [ "$usb_on" = "1" ]; then
    echo " Power Source : USB-C ($((v/1000000)).$(((v/10000)%100)) V @ $((i/1000000)).$(((i/10000)%100)) A)"
else
    echo " Power Source : ON BATTERY ($((bi/1000)) mA)"
fi
echo " Headset Worn : $( [ "$hmt" = "1" ] && echo "YES" || echo "NO" )"
if [ "$p_dis" = "1" ] && [ -n "$fcc" ] && [ "$fcc" -le 150000 ]; then
    echo " Bypass State : ${LIMIT}% FLOAT BYPASS (Locked: $((fcc/1000))mA)"
else
    echo " Bypass State : FAST CHARGE (Thermal Cap: $((fcc/1000))mA)"
fi
echo "========================================="
