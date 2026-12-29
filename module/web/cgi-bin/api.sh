#!/system/bin/sh
export PATH="/system/bin:/vendor/bin:/sbin:$PATH"
MODDIR="/data/adb/modules/qpro_fastcharge"
[ -d "$MODDIR" ] || MODDIR=$(cd "${0%/*}/../.." 2>/dev/null && pwd)
CONF="$MODDIR/mode.conf"
PROP="$MODDIR/module.prop"
PD_DIR="/sys/class/usbpd/usbpd0"
BMS_NODE="/sys/class/power_supply/bms/charge_profile"
FCC_NODE="/sys/class/power_supply/main/force_main_fcc"
PARALLEL_NODE="/sys/class/power_supply/battery/parallel_disable"
SUSPEND_NODE="/sys/class/power_supply/battery/input_suspend"

# Resolve awk (Android toybox awk or Magisk busybox awk)
AWK="awk"
if ! command -v awk >/dev/null 2>&1; then
    for b in "$(magisk --path 2>/dev/null)/.magisk/busybox/busybox" /debug_ramdisk/.magisk/busybox/busybox /sbin/.magisk/busybox/busybox; do
        if [ -x "$b" ]; then
            AWK="$b awk"
            break
        fi
    done
fi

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

# Parse QUERY_STRING (key=val&key2=val2)
HIST_FILE="/dev/.qpro_history.csv"
CHANGED=0
BIND_CHANGED=0
STOP_REQ=0
HIST_REQ=0
CLEAR_REQ=0
if [ -n "$QUERY_STRING" ]; then
    OLD_IFS="$IFS"
    IFS='&'
    for pair in $QUERY_STRING; do
        k="${pair%%=*}"
        v="${pair#*=}"
        case "$k" in
            mode)
                case "$v" in
                    FORCE_9V|PPS) MODE="$v"; CHANGED=1 ;;
                esac
                ;;
            limit)
                case "$v" in
                    ''|*[!0-9]*) ;;
                    *)
                        if [ "$v" -eq 0 ] || { [ "$v" -ge 60 ] && [ "$v" -le 100 ]; }; then
                            LIMIT="$v"
                            CHANGED=1
                        fi
                        ;;
                esac
                ;;
            led)
                case "$v" in
                    AUTO|OFF) LED_MODE="$v"; CHANGED=1 ;;
                esac
                ;;
            hist_hours)
                case "$v" in
                    ''|*[!0-9]*) ;;
                    *)
                        if [ "$v" -ge 1 ] && [ "$v" -le 48 ]; then
                            HIST_HOURS="$v"
                            CHANGED=1
                        fi
                        ;;
                esac
                ;;
            timeout)
                case "$v" in
                    ''|*[!0-9]*) ;;
                    *)
                        if [ "$v" -ge 0 ] && [ "$v" -le 1440 ]; then
                            WEB_TIMEOUT="$v"
                            date +%s > "$MODDIR/httpd.start" 2>/dev/null
                            CHANGED=1
                        fi
                        ;;
                esac
                ;;
            web_bind)
                case "$v" in
                    0.0.0.0|127.0.0.1)
                        if [ "$WEB_BIND" != "$v" ]; then
                            WEB_BIND="$v"
                            CHANGED=1
                            BIND_CHANGED=1
                        fi
                        ;;
                esac
                ;;
            web_on_boot)
                case "$v" in
                    0|1) WEB_ON_BOOT="$v"; CHANGED=1 ;;
                esac
                ;;
            stop)
                [ "$v" = "1" ] && STOP_REQ=1
                ;;
            history)
                [ "$v" = "1" ] && HIST_REQ=1
                ;;
            clear)
                [ "$v" = "1" ] && CLEAR_REQ=1
                ;;
        esac
    done
    IFS="$OLD_IFS"
fi

if [ "$HIST_REQ" = "1" ]; then
    printf "Content-Type: text/csv\r\nCache-Control: no-store\r\n\r\n"
    echo "timestamp,soc,temp_c,bat_v,bat_ma,bat_w,usb_v,usb_a,usb_w,fcc_ma,parallel_disable,mode,limit,bypass_active"
    [ -f "$HIST_FILE" ] && cat "$HIST_FILE" 2>/dev/null
    exit 0
fi

if [ "$CLEAR_REQ" = "1" ]; then
    rm -f "$HIST_FILE" 2>/dev/null
    printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
    printf '{"ok":true,"cleared":true}\n'
    exit 0
fi

if [ "$STOP_REQ" = "1" ]; then
    printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
    printf '{"ok":true,"stopping":true}\n'
    (
        sleep 1
        pkill -f "httpd.*-p .*8765" 2>/dev/null
        rm -f "$MODDIR/httpd.pid" "$MODDIR/httpd.start" "$HIST_FILE"
        _lim_txt="${LIMIT}%"
        [ "$LIMIT" = "0" ] && _lim_txt="OFF"
        sed -i "s#^description=.*#description=[Mode: ${MODE} | Limit: ${_lim_txt}] Thermal-safe 3.0A fast charge and float lock. Tap Action to toggle Web Dashboard (:8765).#" "$PROP" 2>/dev/null
    ) >/dev/null 2>&1 &
    exit 0
fi

if [ "$CHANGED" = "1" ]; then
    printf "MODE=%s\nLIMIT=%s\nLED_MODE=%s\nHIST_HOURS=%s\nWEB_TIMEOUT=%s\nWEB_BIND=%s\nWEB_ON_BOOT=%s\n" \
        "$MODE" "$LIMIT" "$LED_MODE" "$HIST_HOURS" "$WEB_TIMEOUT" "$WEB_BIND" "$WEB_ON_BOOT" > "$CONF"
    if [ "$MODE" = "PPS" ]; then
        resetprop -n persist.vendor.pps.disallowed 0 2>/dev/null
    else
        resetprop -n persist.vendor.pps.disallowed 1 2>/dev/null
        if [ "$(cat "$PD_DIR/contract" 2>/dev/null)" = "explicit" ]; then
            src_id=$(cat "$PD_DIR/src_cap_id" 2>/dev/null)
            target_pdo=""
            if [ -f "$PD_DIR/pdo_h" ]; then
                while IFS= read -r line; do
                    case "$line" in
                        "PDO "*) curr="${line#PDO }" ;;
                        *"Voltage:9000"*) target_pdo="$curr"; break ;;
                    esac
                done < "$PD_DIR/pdo_h"
            fi
            if [ -n "$target_pdo" ] && [ -n "$src_id" ]; then
                echo "$src_id $target_pdo" > "$PD_DIR/select_pdo" 2>/dev/null
            fi
        fi
    fi
    # Re-assert BMS profile 0
    chmod 644 "$BMS_NODE" 2>/dev/null
    echo 0 > "$BMS_NODE" 2>/dev/null
    chmod 444 "$BMS_NODE" 2>/dev/null

    _ip=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -n 1)
    _lim_txt="${LIMIT}%"
    [ "$LIMIT" = "0" ] && _lim_txt="OFF"
    _url="http://${_ip:-127.0.0.1}:8765"
    [ "$WEB_BIND" = "127.0.0.1" ] && _url="http://127.0.0.1:8765"
    sed -i "s#^description=.*#description=[Mode: ${MODE} | Limit: ${_lim_txt} | WebUI: ${_url}] Tap Action to stop Web Dashboard.#" "$PROP" 2>/dev/null

    if [ "$BIND_CHANGED" = "1" ]; then
        touch "$MODDIR/httpd.restart" 2>/dev/null
    fi
fi

# Collect live telemetry
soc=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
status=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
chg_type=$(cat /sys/class/power_supply/battery/charge_type 2>/dev/null)
temp=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
bv=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)
bi=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
uv=$(cat /sys/class/power_supply/usb/voltage_now 2>/dev/null)
ui=$(cat /sys/class/power_supply/usb/input_current_now 2>/dev/null)
usb_on=$(cat /sys/class/power_supply/usb/online 2>/dev/null)
dc_pres=$(cat /sys/class/power_supply/dc/present 2>/dev/null)
dc_vmax=$(cat /sys/class/power_supply/dc/voltage_max 2>/dev/null)
dc_imax=$(cat /sys/class/power_supply/dc/current_max 2>/dev/null)
dc_pd=$(cat /sys/class/power_supply/dc/pd_active 2>/dev/null)
fcc=$(cat "$FCC_NODE" 2>/dev/null)
p_dis=$(cat "$PARALLEL_NODE" 2>/dev/null)
in_susp=$(cat "$SUSPEND_NODE" 2>/dev/null)
chg_prof=$(cat "$BMS_NODE" 2>/dev/null)
soh=$(cat /sys/class/power_supply/bms/soh 2>/dev/null)
cycles=$(cat /sys/class/power_supply/bms/cycle_count 2>/dev/null)
chg_temp=$(cat /sys/class/power_supply/battery/charger_temp 2>/dev/null)
die_health=$(cat /sys/class/power_supply/battery/die_health 2>/dev/null)
vph=$(cat /sys/class/power_supply/usb/voltage_vph 2>/dev/null)
conn_health=$(cat /sys/class/power_supply/usb/connector_health 2>/dev/null)
moisture=$(cat /sys/class/power_supply/usb/moisture_detected 2>/dev/null)
chg_cnt=$(cat /sys/class/power_supply/bms/charge_counter 2>/dev/null)
chg_design=$(cat /sys/class/power_supply/bms/charge_full_design 2>/dev/null)
log_tail=$(tail -n 10 "$MODDIR/service.log" 2>/dev/null | $AWK '{ gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); printf "%s__NL__", $0 }')
hmt=$(getprop sys.hmt.mounted 2>/dev/null)
contract=$(cat "$PD_DIR/contract" 2>/dev/null)
daemon_pid=$(pgrep -f "[q]pro_fastcharge/service.sh" 2>/dev/null | head -n 1)
ip_addr=$(ip -4 addr show wlan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -n 1)

active_pdo=""
if [ "$usb_on" = "1" ] && [ "$contract" = "explicit" ] && [ -f "$PD_DIR/rdo_h" ]; then
    while IFS= read -r line; do
        case "$line" in
            *"Obj Pos:"*)
                pos="${line#*Obj Pos:}"
                active_pdo="${pos%% *}"
                break
                ;;
        esac
    done < "$PD_DIR/rdo_h"
fi

is_charging=0
[ "$usb_on" = "1" ] && is_charging=1
[ "$dc_pres" = "1" ] && is_charging=1

if [ "$dc_pres" = "1" ]; then
    source_name="DOCK"
elif [ "$usb_on" = "1" ]; then
    source_name="USB"
else
    source_name="BATTERY"
fi

LED_TARGET=$((LIMIT - 5))
[ "$LIMIT" -ge 100 ] && LED_TARGET=$((LIMIT - 10))
[ "$LED_TARGET" -lt 0 ] && LED_TARGET=0

if [ "$LIMIT" = "0" ]; then
    led_state="STOCK"
elif [ "$LED_MODE" = "OFF" ]; then
    led_state="OFF"
elif pgrep -f "[c]ustom_led" >/dev/null 2>&1 || pgrep -f "[p]ower_led" >/dev/null 2>&1 || pgrep -f "[r]gb_led" >/dev/null 2>&1; then
    led_state="YIELDED"
elif [ "$is_charging" = "1" ] && [ -n "$soc" ] && [ "$soc" -ge "$LED_TARGET" ]; then
    led_state="DIM_GREEN"
elif [ "$is_charging" = "1" ]; then
    led_state="ORANGE"
else
    led_state="UNPLUGGED"
fi

bypass_active=0
if [ "$p_dis" = "1" ] && [ -n "$fcc" ] && [ "$fcc" -le 150000 ]; then
    bypass_active=1
fi

web_rem=-1
if [ "$WEB_TIMEOUT" -gt 0 ] 2>/dev/null && [ -f "$MODDIR/httpd.start" ]; then
    _now=$(date +%s)
    _start=$(cat "$MODDIR/httpd.start" 2>/dev/null)
    if [ -n "$_start" ]; then
        web_rem=$(( (WEB_TIMEOUT * 60) - (_now - _start) ))
        [ "$web_rem" -lt 0 ] && web_rem=0
    fi
fi

printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n"
$AWK \
    -v mode="$MODE" \
    -v limit="$LIMIT" \
    -v led_mode="$LED_MODE" \
    -v hist_hours="$HIST_HOURS" \
    -v web_timeout="$WEB_TIMEOUT" \
    -v web_bind="$WEB_BIND" \
    -v web_on_boot="$WEB_ON_BOOT" \
    -v web_rem="$web_rem" \
    -v led_state="$led_state" \
    -v led_target="$LED_TARGET" \
    -v soc="${soc:-0}" \
    -v status="${status:-Unknown}" \
    -v chg_type="${chg_type:-N/A}" \
    -v temp="${temp:-0}" \
    -v bv="${bv:-0}" \
    -v bi="${bi:-0}" \
    -v uv="${uv:-0}" \
    -v ui="${ui:-0}" \
    -v src="$source_name" \
    -v usb_on="${usb_on:-0}" \
    -v dc_pres="${dc_pres:-0}" \
    -v dc_vmax="${dc_vmax:-0}" \
    -v dc_imax="${dc_imax:-0}" \
    -v dc_pd="${dc_pd:-0}" \
    -v fcc="${fcc:-0}" \
    -v p_dis="${p_dis:-0}" \
    -v in_susp="${in_susp:-0}" \
    -v chg_prof="${chg_prof:-0}" \
    -v hmt="${hmt:-0}" \
    -v contract="${contract:-none}" \
    -v active_pdo="${active_pdo:-0}" \
    -v bypass="$bypass_active" \
    -v pid="${daemon_pid:-}" \
    -v ip="${ip_addr:-}" \
    -v soh="${soh:-0}" \
    -v cycles="${cycles:-0}" \
    -v chg_temp="${chg_temp:-0}" \
    -v die_health="${die_health:-Unknown}" \
    -v vph="${vph:-0}" \
    -v conn_health="${conn_health:-Unknown}" \
    -v moisture="${moisture:-0}" \
    -v chg_cnt="${chg_cnt:-0}" \
    -v chg_design="${chg_design:-0}" \
    -v log_tail="$log_tail" \
    'BEGIN {
        gsub(/__NL__/, "\\n", log_tail);
        printf "{\"ok\":true,\"mode\":\"%s\",\"limit\":%d,\"led_mode\":\"%s\",\"hist_hours\":%d,\"web_timeout\":%d,\"web_bind\":\"%s\",\"web_on_boot\":%d,\"web_rem_sec\":%d,\"led_state\":\"%s\",\"led_target\":%d,\"soc\":%d,\"status\":\"%s\",\"charge_type\":\"%s\",\"temp_c\":%.1f,\"bat_v\":%.3f,\"bat_ma\":%.1f,\"bat_w\":%.2f,\"usb_v\":%.2f,\"usb_a\":%.2f,\"usb_w\":%.2f,\"source\":\"%s\",\"usb_online\":%d,\"dc_present\":%d,\"dc_vmax\":%.1f,\"dc_imax\":%.1f,\"dc_pd\":%d,\"fcc_ma\":%.0f,\"parallel_disable\":%d,\"input_suspend\":%d,\"charge_profile\":%d,\"hmt_worn\":%d,\"pd_contract\":\"%s\",\"active_pdo\":%d,\"bypass_active\":%d,\"daemon_pid\":\"%s\",\"ip\":\"%s\",\"soh\":%d,\"cycles\":%d,\"chg_temp_c\":%.1f,\"die_health\":\"%s\",\"vph_v\":%.3f,\"conn_health\":\"%s\",\"moisture\":%d,\"chg_cnt_mah\":%.0f,\"chg_design_mah\":%.0f,\"log_tail\":\"%s\"}\n",
        mode, limit, led_mode, hist_hours, web_timeout, web_bind, web_on_boot, web_rem, led_state, led_target,
        soc, status, chg_type, temp/10.0,
        bv/1000000.0, bi/1000.0, (bv/1000000.0)*(bi/1000000.0),
        uv/1000000.0, ui/1000000.0, (uv/1000000.0)*(ui/1000000.0),
        src, usb_on, dc_pres, dc_vmax/1000000.0, dc_imax/1000000.0, dc_pd, fcc/1000.0, p_dis, in_susp, chg_prof, hmt,
        contract, active_pdo, bypass, pid, ip,
        soh, cycles, chg_temp/10.0, die_health, vph/1000000.0, conn_health, moisture, chg_cnt/1000.0, chg_design/1000.0, log_tail
    }'
