# Quest Pro Fast Charge Enforcer

A Magisk module for the Meta Quest Pro (`seacliff`) that stops the headset from throttling charging speeds while worn on your head, and forces chargers onto the 9V profile to keep cable and port temperatures down. *(Tested on Meta firmware v2.5 and v2.6 / 206.)*

## Why this exists

Whenever you put the Quest Pro on, Meta's firmware detects the proximity sensor (`sys.hmt.mounted = 1`) and writes `1` to `/sys/class/power_supply/bms/charge_profile`:

```rc
on property:sys.hmt.mounted=1
    write /sys/class/power_supply/bms/charge_profile 1
```

Setting `charge_profile` to `1` instructs the Qualcomm PM8150B PMIC to drop charging voltage down to 5V. Meta did this purely to keep the cooling fans quiet while the headset is on your face.

However, if you are playing PCVR or standalone over a long Link cable or a power bank:
- Drawing 15W+ at 5V forces **3.0A to 3.6A** across the wire.
- High cable resistance causes severe voltage sag (dropping below 4.5V) and dumps **3W+ of pure heat** directly into your cable and USB-C port connector.

## How it works

1. **Locks the charge profile in memory:**  
   The module sets `/sys/class/power_supply/bms/charge_profile` to `0` and makes the node read-only (`chmod 0444`) in RAM. Android's `init` tries to write `1` when you put the headset on, fails with permission denied, and gives up. Fast charging stays active permanently.  
   *(We do not touch `sys.hmt.mounted`, so proximity sensing, displays, and tracking still sleep and wake naturally with no grey screen glitches).*

2. **Auto-latches to 9V:**  
   When a USB-PD charger or power bank is plugged in, the background daemon checks the charger's advertised PDOs. If it finds 9V (PDO 2), it requests it from the kernel PHY (`/sys/class/usbpd/usbpd0/select_pdo`). This cuts cable current from ~3.5A down to ~1.8A, dropping cable and port heat by more than 70%.

3. **Thermal-Safe 3.0A Fast Charging:**  
   Instead of uncapped 4.8A peaks that quickly overheat the uncooled rear battery pack to 45°C (causing Qualcomm JEITA thermal cutoffs and pulsing orange LEDs), the daemon caps fast charging current to a stable **3.0A (~12W)**. This allows continuous, unbroken fast charging that stays comfortably under 40°C and actually reaches 80% faster overall.

4. **Adaptive Dual-Charger 80% Float Bypass (Zero Drift & Power Bank Safe):**  
   The Quest Pro features a dual-charger architecture consisting of a primary **Qualcomm PM8150B** PMIC and a secondary **Qualcomm SMB1355** parallel booster.
   - **During Fast Charging (< 80%):** Both chargers run in tandem (`parallel_disable = 0`), splitting the current to minimize heat dissipation on each chip.
   - **At Target SOC (default 80%):** The daemon powers down the secondary SMB1355 booster completely (`parallel_disable = 1`) and locks the primary PM8150B into an adaptive float clamp:
     - **On Dock (Pogo Pins):** Clamped to **50 mA** (`force_main_fcc = 50000`), balancing deep-sleep idle draw almost perfectly with virtually zero overnight drift (< 0.3% over 10 hours).
     - **On USB (Power Banks):** Clamped to **100 mA** (`force_main_fcc = 100000`) at target SOC to keep smart power banks awake without creeping above your limit, with **150 mA micro-float** when worn in the hysteresis band (`TARGET - 1..3%`) to hold SOC flat without 3A top-up spikes.
   - **Charge Limit & Auto-Conflict Suppression:**
     - Built-in **60%–100%** charge limit (presets `80%` / `90%` / `100%` + slider, defaulting to **80%**), plus **`OFF (Stock)`** for users who only want `9V` / `PPS` + `charge_profile = 0` with stock charging & LED untouched.
     - Automatically suppresses legacy `charge_limit.sh` scripts (such as older Singularity builds) in memory and keeps them writable so they never fight the hardware float clamp, crash, or cause the power LED to cycle.

5. **True Hardware Power Bypass (VPH_PWR):**  
   Thanks to Qualcomm's NVDC power-path architecture, the XR2 processor, displays, and tracking cameras draw power directly from the external charger via the system rail (`VPH_PWR`). When the 80% float lock is engaged, the battery sits idle behind the BATFET switch without cycling or heating up while you game for hours.

6. **Magisk Action Button -> Live Web Dashboard (`:8765`):**  
   Pressing the **Action** button in Magisk Manager toggles a lightweight local `busybox httpd` dashboard on/off (zero background web overhead when off, works on stock Magisk without WebUI support):
   - Opens automatically at `http://127.0.0.1:8765` in the Quest Browser, prints both local & LAN URLs, and shows the live `http://<headset-ip>:8765` link on the module card in Magisk Manager so you can view it from a PC or phone on the same Wi-Fi.
   - **Live Telemetry & Session Graph:** Auto-refreshing cards + interactive line graph (`Power (W)`, `Bat Current (mA)`, `Voltage (V)`, `SOC & Temp`) with **Export CSV** directly from the browser.
   - **Background RAM History Buffer:** Records every 10s into RAM (`/dev/.qpro_history.csv`, zero flash wear) while the webserver is ON—even if no browser tab is active—with configurable retention (`1h` / `2h` *(default)* / `6h` / `12h` / `24h`). Automatically stops and frees RAM when the webserver shuts down.
   - **Direct Controls, Local-Only Bind & Auto-Stop Safety:** Configure **Rail Mode** (`FORCE 9V` / `PPS DYNAMIC`), **Charge Limit** (`OFF (Stock)` / `80%` / `90%` / `100%` or `60%–100%` slider), **Dim Green LED** (`Auto` / `Off`), **Webserver Bind** (`LAN 0.0.0.0` / `Local Only 127.0.0.1`), **Start on Boot** (`OFF` / `ON`), and **Auto-Stop Timeout** (`15m` / `30m` *(default)* / `2h` / `6h` / `Never`), plus a **Stop Webserver** button.

7. **Night-Friendly Dim Green LED:**  
   When charging and near your target (`TARGET - 5%`, or `90%` when target is `100%`), the side power LED switches to a gentle, dim ambient green (PWM 15) so you can tell at a glance across the room that it's ready without blinding you in the dark. It turns off cleanly the moment you unplug or lift it off the dock, and automatically yields LED control if an external LED script (`custom_led`, `power_led`, or `rgb_led`) is running so custom/lights-off setups never flicker.

## Safety

- **Never touches `/persist`**, `/boot`, or any flash partition.
- Everything runs purely in memory (RAM) and user space (`/data/adb/modules/qpro_fastcharge/`).
- Disabling or removing the module and rebooting instantly restores 100% stock behavior.

## Installation

### Magisk App
1. Download `QProFastCharge-Magisk.zip`.
2. Open Magisk Manager -> Modules -> Install from storage -> pick the zip.
3. Reboot.

### ADB
```bash
adb push QProFastCharge-Magisk.zip /data/local/tmp/
adb shell su -c "magisk --install-module /data/local/tmp/QProFastCharge-Magisk.zip"
```

## Web Dashboard & CLI Controls

- **In Magisk Manager:** Go to Modules, find **Quest Pro Fast Charge Enforcer**, and tap the **Action** button to start or stop the Web Dashboard (`:8765`). When started, it opens `http://127.0.0.1:8765` on the headset and displays the LAN IP (`http://<headset-ip>:8765`) for viewing on a PC or phone.
- **Via ADB:**
  ```bash
  adb shell su -c "sh /data/adb/modules/qpro_fastcharge/action.sh"
  ```
  *(Optional direct arguments: `web-on`, `web-off`, `web-local`, `web-lan`, `status`, `off`, `80`, `90`, `100`, `9v`, or `pps`.)*

## Uninstalling

Disable or remove it in the Magisk app, or run:
```bash
adb shell su -c "rm -rf /data/adb/modules/qpro_fastcharge; chmod 644 /sys/class/power_supply/bms/charge_profile"
```

## Thx Gemini! <3
