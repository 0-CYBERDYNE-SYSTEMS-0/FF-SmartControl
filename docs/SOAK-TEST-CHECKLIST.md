# FarmPal four-hour Raspberry Pi soak test

Use a bench setup with a lamp as the only load. Keep pumps, heaters, and other farm equipment disconnected during the drills.

## Hardware

- Raspberry Pi 5 with 8 GB of RAM
- Official Raspberry Pi 27 W USB-C power supply
- Official Raspberry Pi 5 case with its fan connected
- 64 GB A2 microSD card with the FarmPal image
- One Tasmota or Shelly smart plug and a lamp plugged into it
- One soil moisture or temperature sensor supported by FarmPal
- Ethernet cable and a wired network connection for the Pi

## Run the checklist

1. Flash the FarmPal image to the microSD card. Insert the card, connect Ethernet, and power on the Pi.
2. Open the FarmPal dashboard on the Pi at `http://127.0.0.1:3392` and finish setup. If you work from another computer, forward port 3392 over SSH and open the same address there. The optional Control Center uses port 3393.
3. On the Pi, set `HAL_SIM_MODE=0` and `HAL_UI_ENABLED=true` in `/opt/farmpal/farmpal.env`. Restart with `sudo systemctl restart farmpal`. Check that `systemctl is-active farmpal` prints `active` and the dashboard loads again. Run the commands in this checklist from the FarmPal directory.
4. Discover the smart plug and sensor in the dashboard. Set the plug's FarmPal safe state to **Off**. Keep automation in **Observe Only**. Switch the lamp on and off from the dashboard and check that the sensor shows a recent reading.
5. Sign the logger in from your Pi shell. Run the commands below and enter the dashboard admin password when prompted. A login error needs fixing before you start. The cookie file gives access to your dashboard, so keep it private.

   ```bash
   umask 077
   export SOAK_HAL_COOKIE_JAR="$HOME/.farmpal-soak.cookies"
   python3 -c 'import getpass, json; print(json.dumps({"username": "admin", "password": getpass.getpass("Dashboard password: ")}))' |
       curl --fail --silent --show-error --noproxy '*' --output /dev/null --cookie-jar "$SOAK_HAL_COOKIE_JAR" \
           --header 'Content-Type: application/json' --data-binary @- http://127.0.0.1:3392/api/auth/login
   ```

6. Test a process crash before you start the timed run. Turn the lamp on and run the commands below on the Pi. Wait for systemd to bring FarmPal back without help. Confirm that the lamp returns to off without a dashboard command. Write down the time and result. If the lamp stays on, mark the test as failed and switch it off at the plug.

   ```bash
   pid=$(systemctl show -p MainPID --value farmpal)
   [[ $pid =~ ^[0-9]+$ ]] && (( pid > 1 )) && sudo kill -9 "$pid"
   ```

7. Start the first two hours with `SOAK_DURATION_MIN=120 ./scripts/soak-test-4h.sh`. Keep the terminal open and check that the first CSV row has a temperature, a memory reading, and a positive sensor count. For optional relay timing, export `SOAK_RELAY_TEST_URL` with the lamp plug's URL before you start: `http://127.0.0.1:3392/api/hal/devices/DEVICE_ID/control`. Replace `DEVICE_ID` with the plug's device ID from the HAL device list. The script sends an OFF command every 30 minutes and logs `relay:skipped` if you leave the URL unset.
8. Around minute 60, turn the lamp on from the dashboard and press **E-stop**. Confirm the lamp goes off and **E-stop** shows as active. Try switching the lamp back on from the dashboard and verify that FarmPal blocks it. Leave **E-stop** active through the next CSV row, record the result, then clear it in the dashboard. Do this between relay checks if you enabled relay timing.
9. At minute 120, wait for the first logger to print its result and CSV path. Perform the [power-cut recovery drill](#power-cut-recovery-drill). After recovery, repeat the login from step 5. Re-export the optional relay URL if you used it, then run `SOAK_DURATION_MIN=120 ./scripts/soak-test-4h.sh` again.
10. After another 120 minutes, save both summaries, the CSV, and your drill notes. Both runs append to the same dated CSV if they start on the same day. Save both files if the date changed. Inspect `sudo journalctl -u farmpal` for extra stops or restarts during the test. Remove the cookie file with `rm -- "$SOAK_HAL_COOKIE_JAR"` when you finish. For four hours without the planned outage, run `./scripts/soak-test-4h.sh` with the default settings.

## Power-cut recovery drill

At minute 120, finish the first logger run and run `sync` on the Pi to flush the CSV. Turn the lamp on. Pull power from the Pi while leaving the smart plug and network powered. Write down the time and check what the lamp does while the Pi is off. Reconnect Pi power after 30 seconds.

After boot, run `systemctl is-active farmpal` and confirm it prints `active` without a manual start. Check that the lamp is off without sending a command, and that the dashboard and sensor readings come back. Record the recovery time and lamp state. If the lamp stays on after recovery, switch it off at the plug and mark the drill as failed.

## Read the CSV

| Column | Meaning |
| --- | --- |
| `timestamp` | Sample time in UTC. |
| `cpu_temp_c` | Pi CPU temperature in degrees Celsius. |
| `cpu_governor` | Linux setting that controls how the CPU changes speed. |
| `mem_used_mb` | Total RAM minus available RAM, in MiB (1,024 KiB). |
| `mem_avail_mb` | RAM Linux can make available to applications, in MiB. |
| `disk_free_mb` | Free space on the filesystem holding the CSV, in MiB. |
| `service_state` | Reported state of `farmpal.service`. Expect `active`. |
| `service_restarts` | Systemd's automatic restart counter. It may start above zero and can reset after reboot. |
| `estop_active` | `true` when E-stop is active and `false` when it is clear. |
| `relay_roundtrip_ms` | Milliseconds from the OFF request to FarmPal's acknowledgement. Blank when a row has no successful relay check to report. Watch the lamp to confirm the physical result. |
| `sensor_reads_ok_1h` | Successful sensor checks in the last hour of this run. A successful check finds a reading from the past hour for each registered sensor. The count starts over with each run. |
| `uptime_s` | Whole seconds since the Pi booted. Expect the counter to start over after the power cut. |
| `error_count` | Total failed checks logged so far in this run. Look in the terminal for the reasons. |

Other empty fields mean the logger could not get a value. The default cadence is every five minutes, with a row at the start and at the end. Ctrl+C writes a final row and reports an incomplete run as `FAIL`.

## Pass or fail

Mark the bench test **PASS** when all of these are true.

- Both timed runs print `PASS`. FarmPal stays active and has zero unplanned restarts. The journal shows only the expected crash test and power-cut recovery in their recorded windows.
- Zero relays stay stuck on after the `kill -9` drill or the power-cut drill. FarmPal starts automatically after power returns.
- The mid-run dashboard E-stop switches the lamp off and blocks a new ON command.
- Every CPU sample is below 80 °C and every available-memory sample is at least 100 MiB. Mark a reading of exactly 80 °C as a checklist failure even though the script trips only above 80 °C.
- The sensor keeps reporting. If you enabled relay timing, review each scheduled check in the terminal. The script counts API errors separately from its service, temperature, and memory verdict.

If any item fails, keep the CSV and note the time and the physical lamp state. If the plug stays on or E-stop fails, switch off the plug locally and leave farm equipment disconnected. Check the service logs with `sudo journalctl -u farmpal`. Check the fan and airflow for high temperatures, and check process memory for low available RAM. For missing sensor or E-stop readings, check the dashboard, sensor connection, and logger login. Fix the cause and repeat the full checklist.
