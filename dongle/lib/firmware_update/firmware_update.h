// Firmware updates over Bluetooth: the phone writes a whole firmware image to the spare app slot
// through the Send characteristic. One GATT write is one frame; numbers are little-endian.
//
//   Update 05 id 00 token[16]                asks which firmware runs
//   Update 05 id 01 token[16] size[4]        starts an update of size bytes
//   Image  06 id bytes...                    appended in order until size bytes are in
//   Stop   03 id                             cancels update id while it's coming in
//
//   Result  id 00 versionLo versionHi        for an ask
//   Result  id 00                            once the update has started, and again once the whole
//                                            image is in and checked: the dongle then restarts
//   Result  id code                          the update ended: nothing changes
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "firmware_version.h"
#include "phrase_link.h"

namespace firmware_update {

using phrase_link::Code;

constexpr uint16_t kVersion = PHRASEDECK_DONGLE_FIRMWARE;
// In the image as text, so the app can tell that a file is this firmware, and which version.
extern const char kMarker[];

// How long new firmware waits for the phone before the dongle goes back to the old one.
constexpr uint32_t kTrialMs = 5 * 60 * 1000;
// How long an update may go without more of its image before the dongle drops it.
constexpr uint32_t kStallMs = 30 * 1000;

// Where the new image goes.
class Slot {
  public:
    virtual ~Slot() = default;
    virtual size_t room() = 0;
    virtual bool begin(size_t size) = 0;
    virtual bool write(const uint8_t* bytes, size_t n) = 0;
    virtual void abort() = 0;
};

struct Event {
    enum class Kind {
        None,      // more of the image to come
        Ask,       // notify versionResult
        Started,   // notify Typed (00): the slot is open
        Complete,  // every byte is in the slot: check it, notify, and restart into it
        Failed,    // notify code; an update that was coming in has ended
    };
    Kind kind = Kind::None;
    uint8_t id = 0;
    Code code = Code::Typed;
};

// Takes the frames of one update at a time. Not thread-safe: one task feeds it.
class Updater {
  public:
    explicit Updater(Slot& slot) : slot_(slot) {}
    // Whether this write is the updater's: an update frame, or the Stop of the update coming in.
    bool takes(const uint8_t* data, size_t len) const;
    // idle: nothing types, so an update may start. now: millis().
    Event feed(const uint8_t* data, size_t len, const phrase_link::Token& token, bool idle, uint32_t now);
    // The phone's link dropped. True if that ended an update.
    bool phoneGone();
    // True if an update stopped coming in, which ends it: the app went to sleep, say, with the
    // link still up.
    bool stalled(uint32_t now);
    bool receiving() const { return receiving_; }

  private:
    Event fail(uint8_t id, Code code);
    void drop();

    Slot& slot_;
    bool receiving_ = false;
    uint8_t id_ = 0;
    size_t left_ = 0;
    uint32_t lastAt_ = 0;  // when its Begin or last Image frame came
};

// New firmware's trial: it stays only if the phone reaches it in time, since firmware the phone
// can't reach couldn't be updated again.
class Trial {
  public:
    void start() { on_ = true; }
    // The phone reached this firmware and showed its Token.
    void phoneHere() { here_ = true; }
    // Whether to keep this firmware now. That's a flash write, which can fail: true once a second
    // until end().
    bool wantsKeeping(uint32_t now) {
        if (!on_ || !here_ || (tried_ && now - triedAt_ < 1000)) return false;
        tried_ = true;
        triedAt_ = now;
        return true;
    }
    // Kept, or not to be undone again.
    void end() { on_ = false; }
    bool expired(uint32_t sinceBoot) const { return on_ && !here_ && sinceBoot >= kTrialMs; }

  private:
    bool on_ = false, here_ = false, tried_ = false;
    uint32_t triedAt_ = 0;
};

std::vector<uint8_t> versionResult(uint8_t id, uint16_t version);

}  // namespace firmware_update
