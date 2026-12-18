#include <unity.h>

#include <string>
#include <vector>

#include "firmware_update.h"

void setUp() {}
void tearDown() {}

using firmware_update::Code;
using firmware_update::Event;
using firmware_update::Trial;
using firmware_update::Updater;
using phrase_link::Token;

static const Token kToken = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};

// The spare app slot, in memory.
class FakeSlot : public firmware_update::Slot {
  public:
    size_t room() override { return 1000; }
    bool begin(size_t) override {
        image.clear();
        open = beginWorks;
        return beginWorks;
    }
    bool write(const uint8_t* bytes, size_t n) override {
        if (image.size() + n > failAfter) return false;
        image.insert(image.end(), bytes, bytes + n);
        return true;
    }
    void abort() override {
        open = false;
        aborts++;
    }
    std::vector<uint8_t> image;
    bool open = false, beginWorks = true;
    size_t failAfter = 10000;
    int aborts = 0;
};

static std::vector<uint8_t> frame(uint8_t id, uint8_t what, const Token& token = kToken) {
    std::vector<uint8_t> f = {0x05, id, what};
    f.insert(f.end(), token.begin(), token.end());
    return f;
}

static std::vector<uint8_t> begin(uint8_t id, uint32_t size, const Token& token = kToken) {
    auto f = frame(id, 1, token);
    for (int i = 0; i < 4; i++) f.push_back(uint8_t(size >> (8 * i)));
    return f;
}

static std::vector<uint8_t> data(uint8_t id, size_t n, uint8_t fill = 0xAB) {
    std::vector<uint8_t> f = {0x06, id};
    f.insert(f.end(), n, fill);
    return f;
}

static Event feed(Updater& u, const std::vector<uint8_t>& f, bool idle = true, uint32_t now = 0) {
    return u.feed(f.data(), f.size(), kToken, idle, now);
}

static void expectFailed(const Event& e, uint8_t id, Code code) {
    TEST_ASSERT_EQUAL(int(Event::Kind::Failed), int(e.kind));
    TEST_ASSERT_EQUAL_UINT8(id, e.id);
    TEST_ASSERT_EQUAL(int(code), int(e.code));
}

void test_asking_is_answered_with_the_version() {
    FakeSlot slot;
    Updater u(slot);
    const Event e = feed(u, frame(7, 0));
    TEST_ASSERT_EQUAL(int(Event::Kind::Ask), int(e.kind));
    TEST_ASSERT_EQUAL_UINT8(7, e.id);
    const std::vector<uint8_t> want = {7, 0x00, 0x34, 0x12};
    TEST_ASSERT_TRUE(want == firmware_update::versionResult(7, 0x1234));
}

void test_an_image_goes_to_the_slot_in_order_and_completes_on_its_last_byte() {
    FakeSlot slot;
    Updater u(slot);
    TEST_ASSERT_EQUAL(int(Event::Kind::Started), int(feed(u, begin(3, 300)).kind));
    TEST_ASSERT_TRUE(u.receiving());
    TEST_ASSERT_EQUAL(int(Event::Kind::None), int(feed(u, data(3, 180, 1)).kind));
    const Event e = feed(u, data(3, 120, 2));
    TEST_ASSERT_EQUAL(int(Event::Kind::Complete), int(e.kind));
    TEST_ASSERT_EQUAL_UINT8(3, e.id);
    TEST_ASSERT_FALSE(u.receiving());
    TEST_ASSERT_EQUAL(300, slot.image.size());
    TEST_ASSERT_EQUAL_UINT8(1, slot.image[179]);
    TEST_ASSERT_EQUAL_UINT8(2, slot.image[180]);
    TEST_ASSERT_EQUAL(0, slot.aborts);  // the slot still has to be checked
}

void test_nothing_is_written_without_the_token() {
    FakeSlot slot;
    Updater u(slot);
    Token wrong = kToken;
    wrong[15] ^= 1;
    expectFailed(feed(u, frame(1, 0, wrong)), 1, Code::BadToken);
    expectFailed(feed(u, begin(1, 300, wrong)), 1, Code::BadToken);
    TEST_ASSERT_FALSE(slot.open);
    expectFailed(feed(u, data(1, 10)), 1, Code::BadFrame);
    TEST_ASSERT_EQUAL(0, slot.image.size());
}

void test_frames_have_their_exact_length() {
    FakeSlot slot;
    Updater u(slot);
    auto shortAsk = frame(1, 0);
    shortAsk.pop_back();
    auto longBegin = begin(1, 300);
    longBegin.push_back(0);
    expectFailed(feed(u, shortAsk), 1, Code::BadFrame);
    expectFailed(feed(u, longBegin), 1, Code::BadFrame);
    expectFailed(feed(u, frame(1, 1)), 1, Code::BadFrame);
    expectFailed(feed(u, frame(1, 2)), 1, Code::BadFrame);
    expectFailed(feed(u, {0x05, 1}), 1, Code::BadFrame);
    TEST_ASSERT_FALSE(slot.open);
}

void test_an_image_that_doesnt_fit_the_slot_is_refused() {
    FakeSlot slot;
    Updater u(slot);
    expectFailed(feed(u, begin(1, 1001)), 1, Code::TooLong);
    expectFailed(feed(u, begin(1, 0xFFFFFFFF)), 1, Code::TooLong);
    expectFailed(feed(u, begin(1, 0)), 1, Code::BadFrame);
    TEST_ASSERT_FALSE(slot.open);
}

void test_an_update_waits_for_a_phrase_to_finish_typing() {
    FakeSlot slot;
    Updater u(slot);
    expectFailed(feed(u, begin(1, 300), false), 1, Code::Busy);
    TEST_ASSERT_FALSE(slot.open);
    TEST_ASSERT_EQUAL(int(Event::Kind::Ask), int(feed(u, frame(1, 0), false).kind));
}

void test_more_bytes_than_announced_end_it() {
    FakeSlot slot;
    Updater u(slot);
    feed(u, begin(1, 100));
    expectFailed(feed(u, data(1, 101)), 1, Code::BadFrame);
    TEST_ASSERT_FALSE(slot.open);
    TEST_ASSERT_FALSE(u.receiving());
}

void test_a_slot_that_fails_ends_it() {
    FakeSlot slot;
    Updater u(slot);
    slot.beginWorks = false;
    expectFailed(feed(u, begin(1, 300)), 1, Code::UpdateFailed);
    TEST_ASSERT_FALSE(u.receiving());
    slot.beginWorks = true;
    slot.failAfter = 100;
    feed(u, begin(2, 300));
    expectFailed(feed(u, data(2, 180)), 2, Code::UpdateFailed);
    TEST_ASSERT_FALSE(slot.open);
}

void test_stop_or_a_lost_phone_ends_it() {
    FakeSlot slot;
    Updater u(slot);
    feed(u, begin(1, 300));
    expectFailed(feed(u, {0x03, 1}), 1, Code::NotTyped);
    TEST_ASSERT_FALSE(slot.open);
    feed(u, begin(2, 300));
    TEST_ASSERT_TRUE(u.phoneGone());
    TEST_ASSERT_FALSE(slot.open);
    TEST_ASSERT_FALSE(u.phoneGone());  // nothing to end any more
}

// The phone tried again: what came before is dropped, though the dongle counts as busy with it.
void test_a_new_begin_replaces_an_update_that_never_finished() {
    FakeSlot slot;
    Updater u(slot);
    feed(u, begin(1, 300));
    feed(u, data(1, 100));
    TEST_ASSERT_EQUAL(int(Event::Kind::Started), int(feed(u, begin(2, 50), false).kind));
    TEST_ASSERT_EQUAL(1, slot.aborts);
    TEST_ASSERT_EQUAL(int(Event::Kind::Complete), int(feed(u, data(2, 50)).kind));
    TEST_ASSERT_EQUAL(50, slot.image.size());
}

// Only update frames, and the Stop of an update coming in, are the updater's.
void test_it_takes_only_its_own_frames() {
    FakeSlot slot;
    Updater u(slot);
    const uint8_t ask[] = {0x05, 1}, bytes[] = {0x06, 1}, stop[] = {0x03, 1}, other[] = {0x03, 2}, send[] = {0x01, 1};
    TEST_ASSERT_TRUE(u.takes(ask, 2));
    TEST_ASSERT_TRUE(u.takes(bytes, 2));
    TEST_ASSERT_FALSE(u.takes(stop, 2));
    TEST_ASSERT_FALSE(u.takes(send, 2));
    TEST_ASSERT_FALSE(u.takes(ask, 1));
    feed(u, begin(1, 300));
    TEST_ASSERT_TRUE(u.takes(stop, 2));
    TEST_ASSERT_FALSE(u.takes(other, 2));
}

// The phone's app may be asleep with the link still up: an update that stops coming in ends, so
// Sends work again.
void test_an_update_that_stops_coming_in_is_dropped() {
    using firmware_update::kStallMs;
    FakeSlot slot;
    Updater u(slot);
    TEST_ASSERT_FALSE(u.stalled(kStallMs));  // none coming in
    const uint32_t start = 0xFFFFFF00u;      // millis() wraps during it
    feed(u, begin(1, 300), true, start);
    TEST_ASSERT_FALSE(u.stalled(start + kStallMs - 1));
    feed(u, data(1, 100), true, start + kStallMs - 1);
    TEST_ASSERT_FALSE(u.stalled(start + kStallMs));
    TEST_ASSERT_TRUE(slot.open);
    TEST_ASSERT_TRUE(u.stalled(start + 2 * kStallMs));
    TEST_ASSERT_FALSE(slot.open);
    TEST_ASSERT_FALSE(u.receiving());
    TEST_ASSERT_FALSE(u.stalled(start + 3 * kStallMs));  // once
    expectFailed(feed(u, data(1, 100)), 1, Code::BadFrame);
}

// Only more of this update counts as coming in.
void test_other_frames_dont_keep_a_stalled_update_going() {
    using firmware_update::kStallMs;
    FakeSlot slot;
    Updater u(slot);
    feed(u, begin(1, 300), true, 0);
    feed(u, frame(2, 0), true, kStallMs - 1);
    feed(u, data(9, 10), true, kStallMs - 1);
    TEST_ASSERT_TRUE(u.stalled(kStallMs));
}

// New firmware is on trial until the phone reaches it; if it never does, the old one comes back.
void test_new_firmware_the_phone_never_reaches_is_undone() {
    Trial t;
    TEST_ASSERT_FALSE(t.expired(firmware_update::kTrialMs + 1));  // not on trial: flashed over USB, or kept
    t.start();
    TEST_ASSERT_FALSE(t.wantsKeeping(1000));
    TEST_ASSERT_FALSE(t.expired(firmware_update::kTrialMs - 1));
    TEST_ASSERT_TRUE(t.expired(firmware_update::kTrialMs));
}

void test_new_firmware_the_phone_reaches_is_kept() {
    Trial t;
    t.phoneHere();
    TEST_ASSERT_FALSE(t.wantsKeeping(0));  // not on trial
    t.start();
    t.phoneHere();
    TEST_ASSERT_TRUE(t.wantsKeeping(1000));
    t.end();
    TEST_ASSERT_FALSE(t.wantsKeeping(5000));
    TEST_ASSERT_FALSE(t.expired(firmware_update::kTrialMs));
}

// Keeping it is a flash write, which can fail: it's tried again, a second apart, and firmware the
// phone has reached isn't undone meanwhile.
void test_keeping_new_firmware_is_tried_until_it_works() {
    Trial t;
    t.start();
    t.phoneHere();
    TEST_ASSERT_TRUE(t.wantsKeeping(1000));
    TEST_ASSERT_FALSE(t.wantsKeeping(1999));
    TEST_ASSERT_TRUE(t.wantsKeeping(2000));
    TEST_ASSERT_FALSE(t.expired(firmware_update::kTrialMs));
}

// The app finds the version in the image by this text.
void test_the_marker_names_the_version() {
    const std::string want = "phrasedeck-dongle-firmware=" + std::to_string(firmware_update::kVersion) + ";";
    TEST_ASSERT_EQUAL_STRING(want.c_str(), firmware_update::kMarker);
}

int main() {
    UNITY_BEGIN();
    RUN_TEST(test_asking_is_answered_with_the_version);
    RUN_TEST(test_an_image_goes_to_the_slot_in_order_and_completes_on_its_last_byte);
    RUN_TEST(test_nothing_is_written_without_the_token);
    RUN_TEST(test_frames_have_their_exact_length);
    RUN_TEST(test_an_image_that_doesnt_fit_the_slot_is_refused);
    RUN_TEST(test_an_update_waits_for_a_phrase_to_finish_typing);
    RUN_TEST(test_more_bytes_than_announced_end_it);
    RUN_TEST(test_a_slot_that_fails_ends_it);
    RUN_TEST(test_stop_or_a_lost_phone_ends_it);
    RUN_TEST(test_a_new_begin_replaces_an_update_that_never_finished);
    RUN_TEST(test_it_takes_only_its_own_frames);
    RUN_TEST(test_an_update_that_stops_coming_in_is_dropped);
    RUN_TEST(test_other_frames_dont_keep_a_stalled_update_going);
    RUN_TEST(test_new_firmware_the_phone_never_reaches_is_undone);
    RUN_TEST(test_keeping_new_firmware_is_tried_until_it_works);
    RUN_TEST(test_new_firmware_the_phone_reaches_is_kept);
    RUN_TEST(test_the_marker_names_the_version);
    return UNITY_END();
}
