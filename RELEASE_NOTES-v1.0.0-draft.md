# FarmPal v1.0.0 — the first sellable release

## What it is

FarmPal is grow-room control software for a Raspberry Pi or another Linux host.
It monitors your sensors and checks proposed actions against safety rules before switching your plugs or relays.

## What's new

- FarmPal is sold as a $299 software license or a $449 pre-flashed SD card. You supply the Pi, plugs, and sensors. [Product direction](DIRECTION.md)
- The first-boot wizard ends with a one-click **Turn on suggestions?** option. Accept it to switch from `OBSERVE_ONLY` to `SUGGEST`.
- The discovery wizard's **Golden kit** option provides device presets for the published parts list. [Reference bill of materials](docs/REFERENCE_BOM.md)
- Set `DECISION_ESCALATION=auto` to use a local model first and make one cloud call when confidence is low, a decision is classed as an alert, or sensor readings are anomalous. This is off by default.
- Watering is off by default and requires `FARMPAL_WATERING=1`. Watering actions go through the safety verifier, and a max-run interlock shuts off the pump or valve.
- Safety policy schedule windows and heartbeat active hours now default to UTC. Convert existing policy hours to UTC to keep the same local schedule. Heartbeat windows still accept an explicit `@Region/City` time zone.

## Known limitations

- GPIO relays still need bench validation.
- mDNS discovery relies on `ping` and `curl`.
- Watering requires a passing seven-day soak test with the golden-kit soil probe before it can be claimed as a supported feature.
- License fulfillment runs in mock mode until `LICENSE_SERVER_URL` is configured.

## Install

- For a Raspberry Pi, flash the FarmPal image onto an SD card and boot from it.
- For a source install, extract the archive on your Linux host and run `sudo ./scripts/install.sh` from the extracted directory.

## Hardware tested on

<!-- fill after the 4-hour soak test passes -->

| Host | Device | Firmware | Result |
| --- | --- | --- | --- |
