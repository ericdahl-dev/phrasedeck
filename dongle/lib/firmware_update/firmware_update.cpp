#include "firmware_update.h"

#define PD_TEXT2(x) #x
#define PD_TEXT(x) PD_TEXT2(x)

namespace firmware_update {

const char kMarker[] = "phrasedeck-dongle-firmware=" PD_TEXT(PHRASEDECK_DONGLE_FIRMWARE) ";";

namespace {
constexpr uint8_t kStop = 0x03, kUpdate = 0x05, kImage = 0x06;
constexpr uint8_t kAsk = 0x00, kBegin = 0x01;
constexpr size_t kAskFrame = 3 + 16;            // op, id, what, Token
constexpr size_t kBeginFrame = kAskFrame + 4;   // and the size

Event event(Event::Kind kind, uint8_t id) {
    Event e;
    e.kind = kind;
    e.id = id;
    return e;
}
}  // namespace

bool Updater::takes(const uint8_t* data, size_t len) const {
    if (len < 2) return false;
    return data[0] == kUpdate || data[0] == kImage || (data[0] == kStop && receiving_ && data[1] == id_);
}

void Updater::drop() {
    if (receiving_) slot_.abort();
    receiving_ = false;
}

Event Updater::fail(uint8_t id, Code code) {
    Event e = event(Event::Kind::Failed, id);
    e.code = code;
    return e;
}

bool Updater::phoneGone() {
    const bool was = receiving_;
    drop();
    return was;
}

bool Updater::stalled(uint32_t now) { return receiving_ && now - lastAt_ >= kStallMs && phoneGone(); }

Event Updater::feed(const uint8_t* data, size_t len, const phrase_link::Token& token, bool idle, uint32_t now) {
    if (len < 2) return {};
    const uint8_t op = data[0], id = data[1];
    if (op == kUpdate) {
        const bool ask = len == kAskFrame && data[2] == kAsk;
        if (!ask && !(len == kBeginFrame && data[2] == kBegin)) return fail(id, Code::BadFrame);
        if (!phrase_link::sameToken(data + 3, token)) return fail(id, Code::BadToken);
        if (ask) return event(Event::Kind::Ask, id);
        if (!idle && !receiving_) return fail(id, Code::Busy);
        const uint32_t size = data[19] | uint32_t(data[20]) << 8 | uint32_t(data[21]) << 16 | uint32_t(data[22]) << 24;
        drop();  // a new Begin replaces an update that never finished (the phone tried again)
        if (size == 0) return fail(id, Code::BadFrame);
        if (size > slot_.room()) return fail(id, Code::TooLong);
        if (!slot_.begin(size)) return fail(id, Code::UpdateFailed);
        id_ = id;
        left_ = size;
        lastAt_ = now;
        receiving_ = true;
        return event(Event::Kind::Started, id);
    }
    if (!receiving_ || id != id_) return fail(id, Code::BadFrame);
    if (op == kStop) {
        drop();
        return fail(id, Code::NotTyped);
    }
    const size_t n = len - 2;
    if (n > left_) {
        drop();
        return fail(id, Code::BadFrame);
    }
    if (!slot_.write(data + 2, n)) {
        drop();
        return fail(id, Code::UpdateFailed);
    }
    left_ -= n;
    lastAt_ = now;
    if (left_ > 0) return {};
    receiving_ = false;
    return event(Event::Kind::Complete, id);
}

std::vector<uint8_t> versionResult(uint8_t id, uint16_t version) {
    return {id, uint8_t(Code::Typed), uint8_t(version & 0xFF), uint8_t(version >> 8)};
}

}  // namespace firmware_update
