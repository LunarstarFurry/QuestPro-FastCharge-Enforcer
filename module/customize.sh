ui_print "- Installing Quest Pro Fast Charge Enforcer"
ui_print "- Target: Quest Pro (seacliff)"
ui_print "- Setting script permissions..."
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/web/cgi-bin/api.sh" 0 0 0755
set_perm "$MODPATH/web/index.html" 0 0 0644

ui_print "- Initializing default mode: FORCE_9V (Limit: 80%, LED: AUTO, History: 2h, Web Timeout: 30m)"
printf "MODE=FORCE_9V\nLIMIT=80\nLED_MODE=AUTO\nHIST_HOURS=2\nWEB_TIMEOUT=30\nWEB_BIND=0.0.0.0\nWEB_ON_BOOT=0\n" > "$MODPATH/mode.conf"

SING_SCRIPT="/data/user/0/com.lumi.singularity/files/charge_limit.sh"
if [ -f "$SING_SCRIPT" ]; then
    ui_print "- Restoring write access to Singularity charge_limit.sh..."
    chmod u+w "$SING_SCRIPT" 2>/dev/null
fi

ui_print "- Applying initial fast charging profile in RAM..."
if [ -e "/sys/class/power_supply/bms/charge_profile" ]; then
    chmod 644 /sys/class/power_supply/bms/charge_profile 2>/dev/null
    echo 0 > /sys/class/power_supply/bms/charge_profile 2>/dev/null
    chmod 444 /sys/class/power_supply/bms/charge_profile 2>/dev/null
fi
ui_print "- Done! Fast charging & Auto-9V ready."
