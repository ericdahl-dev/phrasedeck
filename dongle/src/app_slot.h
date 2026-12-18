// The spare app slot a firmware update goes to, and the trial of new firmware (ESP-IDF's app
// rollback: firmware that isn't kept is undone at the next restart, by the bootloader).
#pragma once

#include "firmware_update.h"

namespace app_slot {

// Host task only, except finish().
class Spare : public firmware_update::Slot {
  public:
    size_t room() override;
    bool begin(size_t size) override;
    bool write(const uint8_t* bytes, size_t n) override;
    void abort() override;
    // Checks the whole image (its checksum, SHA-256 and chip) and makes it the one to start next.
    // Takes up to a second and more stack than the host task has: call it from the loop task.
    bool finish();

  private:
    uint32_t handle_ = 0;
};

// Whether this firmware just came over Bluetooth and hasn't been kept yet.
bool onTrial();
bool keep();
// Back to the firmware before this one. Returns only if it can't.
void undo();

}  // namespace app_slot
