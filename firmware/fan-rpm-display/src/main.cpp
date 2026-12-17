#include <Arduino.h>
#include <U8g2lib.h>
#include <Wire.h>
#include <driver/pcnt.h>

// ---- Pins (ESP32 DevKit) ----
#define TACH_PIN 27     // fan white wire (tach), 4.7-10k pull-up to 3V3
#define OLED_SDA 21
#define OLED_SCL 22

#define TACH_PCNT_UNIT PCNT_UNIT_0

// 72x40 SSD1306 OLED (NFP1315) on hardware I2C, address 0x3C
U8G2_SSD1306_72X40_ER_F_HW_I2C u8g2(U8G2_R0, U8X8_PIN_NONE, OLED_SCL, OLED_SDA);

volatile uint32_t lastEdgeUs = 0;
volatile uint32_t periodUs   = 0;

// Called by the PCNT once per (hardware-filtered) falling edge
void IRAM_ATTR onTach(void *) {
  uint32_t now = micros();
  uint32_t dt = now - lastEdgeUs;
  if (dt > 1000) {            // ignore glitches (<1 ms between pulses)
    periodUs = dt;
    lastEdgeUs = now;
  }
}

// A plain GPIO FALLING interrupt on the ESP32 also fires on slow/noisy rising
// edges, which double-counts the open-collector tach. The PCNT has a hardware
// glitch filter and only counts falling edges.
void setupTach() {
  pcnt_config_t cfg = {};
  cfg.pulse_gpio_num = TACH_PIN;
  cfg.ctrl_gpio_num  = PCNT_PIN_NOT_USED;
  cfg.channel        = PCNT_CHANNEL_0;
  cfg.unit           = TACH_PCNT_UNIT;
  cfg.pos_mode       = PCNT_COUNT_DIS;   // ignore rising edges
  cfg.neg_mode       = PCNT_COUNT_INC;   // count falling edges
  cfg.lctrl_mode     = PCNT_MODE_KEEP;
  cfg.hctrl_mode     = PCNT_MODE_KEEP;
  cfg.counter_h_lim  = 1;                // interrupt + auto-reset on every pulse
  cfg.counter_l_lim  = 0;
  pcnt_unit_config(&cfg);

  pcnt_set_filter_value(TACH_PCNT_UNIT, 1023);   // reject pulses < ~12.8 us (1023 APB cycles)
  pcnt_filter_enable(TACH_PCNT_UNIT);

  pcnt_event_enable(TACH_PCNT_UNIT, PCNT_EVT_H_LIM);
  pcnt_counter_pause(TACH_PCNT_UNIT);
  pcnt_counter_clear(TACH_PCNT_UNIT);
  pcnt_isr_service_install(0);
  pcnt_isr_handler_add(TACH_PCNT_UNIT, onTach, nullptr);
  pcnt_counter_resume(TACH_PCNT_UNIT);
}

// u8g2 only writes the 72x40 window (columns 28-99) of the SSD1306's 128x64 RAM.
// Zero all of it once so power-on garbage can't show at the panel edges.
void clearFullDisplayRam() {
  static const uint8_t zeros[128] = {0};
  u8x8_t *u8x8 = u8g2.getU8x8();
  u8x8_cad_StartTransfer(u8x8);
  for (uint8_t page = 0; page < 8; page++) {
    u8x8_cad_SendCmd(u8x8, 0xb0 | page);   // page address
    u8x8_cad_SendCmd(u8x8, 0x10);          // column high nibble = 0
    u8x8_cad_SendCmd(u8x8, 0x00);          // column low nibble = 0
    u8x8_cad_SendData(u8x8, sizeof(zeros), (uint8_t *)zeros);
  }
  u8x8_cad_EndTransfer(u8x8);
}

float rpmFiltered = 0;

void setup() {
  Serial.begin(115200);
  pinMode(TACH_PIN, INPUT_PULLUP);
  setupTach();

  u8g2.begin();
  clearFullDisplayRam();
  u8g2.setContrast(255);
}

void loop() {
  static uint32_t lastDraw = 0;
  if (millis() - lastDraw < 200) return;   // 5 Hz refresh
  lastDraw = millis();

  // 1 pulse per revolution -> RPM = 60e6 / period(us)
  noInterrupts();
  uint32_t p = periodUs;
  uint32_t lastEdge = lastEdgeUs;
  interrupts();
  uint32_t sinceEdge = micros() - lastEdge;

  float rpm = 0;
  if (p > 0 && sinceEdge < 1000000UL) {    // no pulse for 1 s => stopped
    rpm = 60000000.0f / p;
  }
  rpmFiltered = (rpm == 0) ? 0 : 0.7f * rpmFiltered + 0.3f * rpm;

  char buf[8];
  snprintf(buf, sizeof(buf), "%d", (int)(rpmFiltered + 0.5f));

  // Fill the 72x40 panel: 13 px label on rows 0-12, 24 px digits on rows 16-39
  u8g2.clearBuffer();
  u8g2.setFont(u8g2_font_10x20_tr);
  int w = u8g2.getStrWidth("FAN RPM");
  u8g2.drawStr((72 - w) / 2, 13, "FAN RPM");

  u8g2.setFont(u8g2_font_logisoso24_tn);
  w = u8g2.getStrWidth(buf);
  u8g2.drawStr((72 - w) / 2, 40, buf);
  u8g2.sendBuffer();

  Serial.println(buf);
}
