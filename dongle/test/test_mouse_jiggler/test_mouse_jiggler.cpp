#include <unity.h>

#include <vector>

#include "mouse_jiggler.h"

void setUp() {}
void tearDown() {}

using mouse_jiggler::Jiggler;
using mouse_jiggler::kIntervalMs;

// Polls the Jiggler every 20 ms, as the dongle's loop does, and keeps the moves it makes.
struct Run {
    Jiggler jiggler;
    uint32_t now = 0;
    bool on = true;
    bool clear = true;
    bool taken = true;  // the Computer takes the report
    int tries = 0;
    std::vector<int> moves;

    void forMs(uint32_t ms) {
        for (uint32_t t = 0; t < ms; t += 20) {
            now += 20;
            jiggler.poll(on, clear, now, [&](int8_t dx) {
                tries++;
                if (taken) moves.push_back(dx);
                return taken;
            });
        }
    }
};

// One pixel right, then one pixel back: the pointer never wanders off.
void test_it_moves_one_pixel_each_interval_there_and_back() {
    Run r;
    r.forMs(kIntervalMs * 4 + 1000);
    const std::vector<int> want = {1, -1, 1, -1};
    TEST_ASSERT_TRUE(want == r.moves);
}

// Computers can lock or sleep after as little as 1 minute, so a move comes sooner than that.
void test_the_interval_is_under_a_minute() { TEST_ASSERT_TRUE(kIntervalMs < 60 * 1000); }

void test_off_never_moves() {
    Run r;
    r.on = false;
    r.forMs(kIntervalMs * 3);
    TEST_ASSERT_EQUAL(0, r.tries);
}

// Turning it on starts a whole interval, however long it was off.
void test_turning_it_on_waits_a_whole_interval() {
    Run r;
    r.on = false;
    r.forMs(kIntervalMs * 3);
    r.on = true;
    r.forMs(kIntervalMs - 1000);
    TEST_ASSERT_EQUAL(0, r.tries);
    r.forMs(2000);
    TEST_ASSERT_EQUAL(1, r.moves.size());
}

// While a Phrase types, or the Computer is asleep or unplugged, it holds off, then makes one move
// and not one for each it missed.
void test_it_holds_off_until_clear_then_moves_once() {
    Run r;
    r.clear = false;
    r.forMs(kIntervalMs * 3);
    TEST_ASSERT_EQUAL(0, r.tries);
    r.clear = true;
    r.forMs(1000);
    TEST_ASSERT_EQUAL(1, r.moves.size());
}

// A move the Computer didn't take waits for the next interval, and goes the same way then.
void test_a_move_not_taken_is_tried_again_next_interval() {
    Run r;
    r.taken = false;
    r.forMs(kIntervalMs + 1000);
    TEST_ASSERT_EQUAL(1, r.tries);
    r.taken = true;
    r.forMs(kIntervalMs * 2);
    const std::vector<int> want = {1, -1};
    TEST_ASSERT_TRUE(want == r.moves);
}

void test_it_keeps_time_across_the_millis_wrap() {
    Run r;
    r.now = 0xFFFFFFFFu - kIntervalMs / 2;
    r.forMs(kIntervalMs - 1000);
    TEST_ASSERT_EQUAL(0, r.tries);
    r.forMs(2000);
    TEST_ASSERT_EQUAL(1, r.moves.size());
}

int main() {
    UNITY_BEGIN();
    RUN_TEST(test_it_moves_one_pixel_each_interval_there_and_back);
    RUN_TEST(test_the_interval_is_under_a_minute);
    RUN_TEST(test_off_never_moves);
    RUN_TEST(test_turning_it_on_waits_a_whole_interval);
    RUN_TEST(test_it_holds_off_until_clear_then_moves_once);
    RUN_TEST(test_a_move_not_taken_is_tried_again_next_interval);
    RUN_TEST(test_it_keeps_time_across_the_millis_wrap);
    return UNITY_END();
}
