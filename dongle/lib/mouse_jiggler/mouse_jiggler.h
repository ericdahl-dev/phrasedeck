// The mouse jiggler: while it's on, the dongle moves the Computer's pointer by one pixel now and
// then, so the Computer doesn't count as idle. The phone turns it on and off.
#pragma once

#include <cstdint>

namespace mouse_jiggler {

// Under a minute: the shortest time a Computer can be set to lock or turn its screen off after.
constexpr uint32_t kIntervalMs = 45 * 1000;

class Jiggler {
  public:
    // Call often, with millis(). clear: the Computer is awake and no Phrase is typing. move(dx)
    // sends one mouse report and says whether the Computer took it. Moves go right, then back
    // left, so the pointer is never more than a pixel from where the user left it.
    template <typename Move>
    void poll(bool on, bool clear, uint32_t now, Move move) {
        if (on != on_) {
            on_ = on;
            since_ = now;
        }
        if (!on_ || !clear || now - since_ < kIntervalMs) return;
        since_ = now;
        if (move(dx_)) dx_ = int8_t(-dx_);
    }

  private:
    bool on_ = false;
    uint32_t since_ = 0;
    int8_t dx_ = 1;
};

}  // namespace mouse_jiggler
