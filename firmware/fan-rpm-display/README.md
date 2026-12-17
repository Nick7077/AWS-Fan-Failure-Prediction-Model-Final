# Fan RPM Display

ESP32 firmware that measures the speed of an ebm-papst R3G190-RD47-04 fan from its tach output and shows the RPM on a 72x40 OLED. It also prints the RPM to serial.

## Hardware

- ESP32 DevKit (classic ESP32, `esp32dev` board target, e.g. DevKit V1 30/38-pin)
- ebm-papst R3G190-RD47-04 fan (open-collector tach, 1 pulse per revolution)
- NFP1315 72x40 SSD1306 OLED, hardware I2C address `0x3C` (driven by `olikraus/U8g2@^2.35.19`)

## Wiring

| Signal | ESP32 pin | Notes |
| --- | --- | --- |
| Fan tach (white wire) | GPIO 27 | 4.7-10 kΩ pull-up to 3V3 |
| OLED SDA | GPIO 21 | |
| OLED SCL | GPIO 22 | |

## How it works

- `GPIO 27` enables the internal `INPUT_PULLUP` alongside the external 4.7-10 kΩ pull-up to 3V3.
- Tach pulses are counted by the ESP32 `PCNT_UNIT_0` peripheral, which counts only falling edges and applies a hardware glitch filter (`1023` APB cycles, rejecting pulses under ~12.8 µs). A plain GPIO interrupt would double-count the slow, noisy edges of the open-collector tach.
- Inside the PCNT ISR (`onTach`), RPM is computed from the time between edges (`60e6 / period_us`); edges less than 1 ms (`1000` µs) apart are ignored as glitches. It is smoothed with an exponential filter: each refresh takes `0.7 × previous + 0.3 × new` (time constant about 0.6 s).
- If no pulse arrives for 1 s (`1000000` µs), the fan is reported as stopped (`0` RPM).
- On startup, `clearFullDisplayRam()` zeros the SSD1306's full 128×64 controller RAM so power-on garbage does not appear outside U8g2's 72×40 active window (columns 28–99).
- The OLED (`FAN RPM` header in `u8g2_font_10x20_tr`, integer value in `u8g2_font_logisoso24_tn`) and serial output refresh at 5 Hz (every 200 ms).

## Build and flash

Requires [PlatformIO](https://platformio.org/) (`platformio.ini` configures `espressif32`, `framework = arduino`, `upload_speed = 921600`, `monitor_speed = 115200`, and `olikraus/U8g2@^2.35.19`). From this directory:

```sh
pio run                  # build
pio run -t upload        # flash
pio device monitor       # serial output at 115200 baud
```

Or open this directory (not the repo root) in VS Code with the PlatformIO extension.

## Serial output

One line per refresh (115200 baud), containing only the filtered RPM as an integer. `0` means the fan is stopped.

## Integration with daq/

[`daq/`](../../daq/) reads these lines over USB with `lib/openTach.m` and
`lib/readTach.m`: with `cfg.TachPort = "auto"` in `daq_config.m` it finds the ESP32 as the serial port that
sends whole numbers. Every run saves the readings to its `_rpm.csv`. Windows needs the Silicon Labs CP210x
driver for the board's USB chip; on the lab PC the ESP32 is COM3. Close any serial monitor first: only one
program can hold the port.
