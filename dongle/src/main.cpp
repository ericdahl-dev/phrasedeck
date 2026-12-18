// Phrasedeck USB dongle spike (#198). Tasks:
//   NimBLE host  Send writes -> phrase_link::Receiver -> a job for the typing task; Stop;
//                the mouse jiggler's switch; a firmware update into the spare app slot
//   typing       one Send at a time on the USB keyboard, then its Result notify and the speed log
//   loop         BOOT long press, the mouse jiggler, checking a new firmware image and restarting
//                into it, keeping or undoing new firmware, serial commands (heap, speed, interval,
//                jiggler, status, forget)
#include <Arduino.h>
#include <Preferences.h>
#include <esp_heap_caps.h>

#include <atomic>
#include <string>

#include "app_slot.h"
#include "ble_link.h"
#include "dongle_trust.h"
#include "firmware_update.h"
#include "mouse_jiggler.h"
#include "phrase_link.h"
#include "usb_keyboard.h"
#include "usb_typing.h"

namespace {

constexpr int kBootPin = 0;  // BOOT, active low
constexpr uint32_t kResetHoldMs = 5000;
constexpr uint32_t kTypingStack = 8192;

// The one Send being typed. The task that wins g_typing (false -> true) fills it and wakes the
// typing task, which clears g_typing when done; nobody else touches it in between.
struct Job {
    std::string text;
    uint8_t id = 0;
    bool enter = false;
    bool fromPhone = false;  // false: the serial speed test, with no Result to notify
};
Job g_job;
std::atomic<bool> g_typing{false};
std::atomic<bool> g_stop{false};
std::atomic<uint32_t> g_interval{usb_typing::kDefaultKeyIntervalMs};
std::atomic<bool> g_jigglerOn{false};
TaskHandle_t g_typingTask = nullptr;

phrase_link::Receiver g_receiver;  // host task only

// A firmware update holds g_typing from its Begin until it ends, so nothing types meanwhile. The
// host task takes the image; once it's all in, the loop task checks it and restarts.
app_slot::Spare g_spare;
firmware_update::Updater g_updater(g_spare);  // host task only
std::atomic<int> g_install{-1};               // the id of an update that's all in
std::atomic<bool> g_phoneHere{false};        // the phone reached this firmware, with its Token

void logHeap(const char* when) {
    Serial.printf("heap (%s): internal free %u, largest %u, least since boot %u; psram free %u; typing stack left %u\n",
                  when, heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                  heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
                  heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL), heap_caps_get_free_size(MALLOC_CAP_SPIRAM),
                  g_typingTask == nullptr ? 0u : unsigned(uxTaskGetStackHighWaterMark(g_typingTask) * sizeof(StackType_t)));
}

// Claims the typing task for one Send. False if one is typing already.
bool startJob(const std::string& text, uint8_t id, bool enter, bool fromPhone) {
    bool idle = false;
    if (!g_typing.compare_exchange_strong(idle, true)) return false;
    g_job.text.assign(text);  // reserved at boot: no allocation for a Phrase up to the limit
    g_job.id = id;
    g_job.enter = enter;
    g_job.fromPhone = fromPhone;
    g_stop.store(false);  // here, not in the typing task, so a Stop right after can't be lost
    xTaskNotifyGive(g_typingTask);
    return true;
}

// Turns the mouse jiggler on or off. If it can't be saved it stays as it was.
void setJiggler(bool on) {
    if (g_jigglerOn.load() == on) return;
    if (ble_link::saveJiggler(on)) g_jigglerOn.store(on);
    Serial.printf("mouse jiggler: %s\n", g_jigglerOn.load() ? "on" : "off");
}

// NimBLE host task: one write of a firmware update.
void onUpdateWrite(const uint8_t* data, size_t len, const phrase_link::Token& token) {
    using firmware_update::Event;
    bool holds = g_updater.receiving();
    if (!holds) {
        bool idle = false;
        holds = g_typing.compare_exchange_strong(idle, true);
    }
    const Event e = g_updater.feed(data, len, token, holds, millis());
    switch (e.kind) {
        case Event::Kind::None: return;
        case Event::Kind::Ask:
            g_phoneHere.store(true);
            ble_link::notify(firmware_update::versionResult(e.id, firmware_update::kVersion));
            break;
        case Event::Kind::Started:
            Serial.println("firmware: an update is coming in");
            ble_link::hurry();
            ble_link::notify(phrase_link::result(e.id, phrase_link::Code::Typed, ""));
            return;
        case Event::Kind::Complete:
            Serial.printf("firmware: all in; bluetooth task stack left %u\n",
                          unsigned(uxTaskGetStackHighWaterMark(nullptr) * sizeof(StackType_t)));
            g_install.store(e.id);  // the loop task has g_typing now
            return;
        case Event::Kind::Failed:
            Serial.printf("firmware: no update, code %u\n", unsigned(e.code));
            ble_link::notify(phrase_link::result(e.id, e.code, ""));
            break;
    }
    if (holds && !g_updater.receiving()) g_typing.store(false);
}

// NimBLE host task: the phone's connection ended.
void onPhoneGone() {
    if (!g_updater.phoneGone()) return;
    Serial.println("firmware: the phone left before the update was in; nothing changed");
    g_typing.store(false);
}

// NimBLE host task, once a second.
void onTick() {
    if (!g_updater.stalled(millis())) return;
    Serial.println("firmware: the update stopped coming in; nothing changed");
    g_typing.store(false);
}

// Loop task: an update that's all in.
void install(uint8_t id) {
    const bool ok = g_spare.finish();
    ble_link::notify(phrase_link::result(id, ok ? phrase_link::Code::Typed : phrase_link::Code::UpdateFailed, ""));
    Serial.println(ok ? "firmware: updated; restarting" : "firmware: the image is damaged; nothing changed");
    if (!ok) {
        g_typing.store(false);
        return;
    }
    delay(500);  // the Result has to reach the phone
    ESP.restart();
}

// NimBLE host task: one write from the phone.
void onSendWrite(const uint8_t* data, size_t len, const phrase_link::Token& token) {
    if (g_updater.takes(data, len)) {
        onUpdateWrite(data, len, token);
        return;
    }
    const phrase_link::Event e = g_receiver.feed(data, len, token);
    switch (e.kind) {
        case phrase_link::Event::Kind::None: return;
        case phrase_link::Event::Kind::Ready:
            g_phoneHere.store(true);
            if (!startJob(g_receiver.text(), e.id, e.enter, true)) {
                ble_link::notify(phrase_link::result(e.id, phrase_link::Code::Busy, ""));
            }
            return;
        case phrase_link::Event::Kind::Done:
            Serial.printf("send %u: not typed, code %u\n", e.id, unsigned(e.code));
            ble_link::notify(phrase_link::result(e.id, e.code, ""));
            return;
        case phrase_link::Event::Kind::Stop:
            if (g_typing.load() && g_job.fromPhone && g_job.id == e.id) g_stop.store(true);
            return;
        case phrase_link::Event::Kind::Jiggler:
            g_phoneHere.store(true);
            if (e.jiggler != phrase_link::Jiggler::Ask) setJiggler(e.jiggler == phrase_link::Jiggler::On);
            ble_link::notify(phrase_link::jigglerResult(e.id, g_jigglerOn.load()));
            return;
    }
}

void typingTask(void*) {
    usb_keyboard::Port usb;
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        const uint32_t interval = g_interval.load();
        send::KeyStats stats;
        const usb_typing::Outcome out = usb_typing::type(g_job.text, g_job.enter, usb, g_stop, interval, &stats);
        if (g_job.fromPhone) ble_link::notify(phrase_link::result(g_job.id, out.code, out.bad));
        Serial.printf("send %u: code %u%s%s\n", g_job.id, unsigned(out.code), out.bad.empty() ? "" : ", can't type ",
                      out.bad.c_str());
        if (stats.keys > 0) Serial.println(usb_typing::speedLine(stats, interval).c_str());
        logHeap("after a Send");
        g_typing.store(false);
    }
}

void loadInterval() {
    Preferences p;
    if (!p.begin("dongle-dev", true)) return;
    // A dongle that saved an interval keeps it; one that never did types at the default.
    g_interval.store(usb_typing::keyInterval(p.isKey("interval"), p.getUInt("interval", 0)));
    p.end();
}

void saveInterval(uint32_t ms) {
    g_interval.store(ms);
    Preferences p;
    if (!p.begin("dongle-dev", false)) return;
    p.putUInt("interval", ms);
    p.end();
}

void status() {
    usb_keyboard::Port usb;
    Serial.printf("status: usb %s, phone %s, key interval %u ms, mouse jiggler %s, firmware %u%s, %s\n", usb.ready() ? "ready" : "not ready",
                  ble_link::phoneConnected() ? "connected" : ble_link::hasPhone() ? "bonded, not connected" : "none yet",
                  unsigned(g_interval.load()), g_jigglerOn.load() ? "on" : "off", unsigned(firmware_update::kVersion),
                  app_slot::onTrial() ? " (on trial)" : "", g_typing.load() ? "typing" : "idle");
}

// The serial `forget` and the BOOT long press: the same forget, with the same wait for BOOT.
void forgetPhone(const char* why) {
    Serial.printf("%s: forgetting the phone\n", why);
    ble_link::forgetPhoneAndRestart(kBootPin);  // returns only if it couldn't
}

// Serial commands, one per line, over the USB CDC port.
void command(const String& line) {
    if (line == "heap") {
        logHeap("now");
    } else if (line == "status") {
        status();
    } else if (line == "stop") {
        g_stop.store(true);
    } else if (line == "forget") {
        forgetPhone("forget");
    } else if (line == "jiggler on" || line == "jiggler off") {
        setJiggler(line == "jiggler on");
    } else if (line.startsWith("interval ")) {
        const long ms = line.substring(9).toInt();
        if (ms < 0 || ms > 100) {
            Serial.println("interval: 0 to 100 ms");
            return;
        }
        saveInterval(uint32_t(ms));
        Serial.printf("key interval %ld ms (saved)\n", ms);
    } else if (line == "speed" || line.startsWith("speed ")) {
        long n = line.length() > 6 ? line.substring(6).toInt() : 2000;
        if (n < 1 || n > long(phrase_link::kMaxPhrase)) n = 2000;
        // Time to click into an empty text editor on the Computer first.
        Serial.printf("speed: typing %ld characters in 5 s: click into an empty text editor\n", n);
        delay(5000);
        if (!startJob(usb_typing::speedPhrase(size_t(n)), 0, false, false)) Serial.println("speed: busy");
    } else if (line.length() > 0) {
        Serial.println("commands: heap, status, speed [n], interval <ms>, jiggler on|off, stop, forget");
    }
}

String g_line;
dongle_trust::Hold g_hold(kResetHoldMs);
mouse_jiggler::Jiggler g_jiggler;  // loop task only
firmware_update::Trial g_trial;    // loop task only

}  // namespace

void setup() {
    pinMode(kBootPin, INPUT_PULLUP);
    g_job.text.reserve(phrase_link::kMaxPhrase);
    usb_keyboard::start();  // USB itself is up already: the core starts it for CDC on boot
    Serial.println(firmware_update::kMarker);  // also keeps it in the image, for the app to find
    if (app_slot::onTrial()) g_trial.start();
    loadInterval();
    g_jigglerOn.store(ble_link::loadJiggler());
    if (xTaskCreate(typingTask, "typing", kTypingStack, nullptr, 5, &g_typingTask) != pdPASS) {
        Serial.println("couldn't start the typing task");
        return;  // no typing: don't take Sends
    }
    if (!ble_link::start(onSendWrite, onPhoneGone, onTick)) Serial.println("ble: couldn't start");
    status();
    logHeap("boot");
}

void loop() {
    if (g_hold.update(digitalRead(kBootPin) == LOW, millis())) {
        forgetPhone("BOOT held 5 s");
    }
    const int arrived = g_install.exchange(-1);
    if (arrived >= 0) install(uint8_t(arrived));
    if (g_phoneHere.exchange(false)) g_trial.phoneHere();
    if (g_trial.wantsKeeping(millis())) {
        const bool kept = app_slot::keep();
        if (kept) g_trial.end();
        Serial.println(kept ? "firmware: the phone is here; keeping this version"
                            : "firmware: couldn't keep this version; trying again");
    }
    if (g_trial.expired(millis()) && !g_typing.load()) {
        Serial.println("firmware: the phone never came; going back to the version before");
        g_trial.end();  // one try
        app_slot::undo();
    }
    usb_keyboard::Port usb;
    g_jiggler.poll(g_jigglerOn.load(), usb.ready() && !g_typing.load(), millis(), usb_keyboard::moveMouse);
    while (Serial.available() > 0) {
        const char c = char(Serial.read());
        if (c == '\n' || c == '\r') {
            g_line.trim();
            command(g_line);
            g_line = "";
        } else if (g_line.length() < 64) {
            g_line += c;
        }
    }
    delay(20);
}
