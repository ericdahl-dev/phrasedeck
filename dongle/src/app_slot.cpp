#include "app_slot.h"

#include <esp_ota_ops.h>

// Arduino's startup keeps new firmware as soon as it boots. Wait for the phone instead.
extern "C" bool verifyRollbackLater() { return true; }

namespace app_slot {
namespace {
const esp_partition_t* spare() { return esp_ota_get_next_update_partition(nullptr); }
}  // namespace

size_t Spare::room() { return spare() == nullptr ? 0 : spare()->size; }

// Erases as it writes, a sector at a time: erasing the whole slot first would hold up the link.
bool Spare::begin(size_t) {
    return spare() != nullptr && esp_ota_begin(spare(), OTA_WITH_SEQUENTIAL_WRITES, &handle_) == ESP_OK;
}

bool Spare::write(const uint8_t* bytes, size_t n) { return esp_ota_write(handle_, bytes, n) == ESP_OK; }

void Spare::abort() { esp_ota_abort(handle_); }

bool Spare::finish() { return esp_ota_end(handle_) == ESP_OK && esp_ota_set_boot_partition(spare()) == ESP_OK; }

bool onTrial() {
    esp_ota_img_states_t state;
    return esp_ota_get_state_partition(esp_ota_get_running_partition(), &state) == ESP_OK &&
           state == ESP_OTA_IMG_PENDING_VERIFY;
}

bool keep() { return esp_ota_mark_app_valid_cancel_rollback() == ESP_OK; }

void undo() { esp_ota_mark_app_invalid_rollback_and_reboot(); }

}  // namespace app_slot
