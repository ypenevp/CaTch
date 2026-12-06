#include "dataset/DatasetRecorder.h"

#include "config.h"
#include "secrets.h"
#include "core/Log.h"

// One activity of the recording protocol. The name is the "scenario" label in
// the dataset; record_dataset.py maps it to the AI model's activity classes.
struct Activity {
    const char *name;
    uint32_t durationMs;     // at most RECORDER_MAX_TAKE_MS
    bool isFall;
};

static const Activity ACTIVITIES[] = {
    // Still postures (sitting and lying differ only in the gravity direction)
    {"standing_still", 30000, false},
    {"sitting_still", 30000, false},
    {"lying_still", 30000, false},
    // Moving
    {"walking", 30000, false},
    {"stairs_up", 20000, false},
    {"stairs_down", 20000, false},
    // Transitions: stand still, do it once, stay still until the end beep
    {"sit_down", 10000, false},
    {"stand_up", 10000, false},
    {"sit_down_hard", 10000, false},   // dropping onto the chair, close to a fall
    {"lie_down", 15000, false},
    {"get_up", 15000, false},
    // Bending and leaning
    {"bend_pick_up", 15000, false},
    {"lean_side", 15000, false},
    {"tie_shoe", 20000, false},
    // Wrist movements and knocks that are not falls
    {"arm_gestures", 30000, false},
    {"clap", 10000, false},
    {"device_dropped", 10000, false},  // the bracelet alone falls on the floor
    // Falls onto a mattress: stand still, fall, lie still until the end beep
    {"fall_forward", 15000, true},
    {"fall_backward", 15000, true},
    {"fall_side", 15000, true},
    {"fall_from_chair", 15000, true},
    {"fall_collapse", 15000, true},    // slow fall, e.g. fainting
};

#define ACTIVITY_COUNT (sizeof(ACTIVITIES) / sizeof(ACTIVITIES[0]))

static RecorderState state = RecorderState::Idle;
static uint8_t activityIndex = 0;
static uint32_t stateStartedAt = 0;

// RAM buffer for one take, allocated only in recording mode
static MotionSample *samples = NULL;
static uint16_t sampleCount = 0;
static uint16_t sentCount = 0;
static bool beginSent = false;
static uint16_t takeNumber = 0;   // last sent take, from 1 after power-on
static uint16_t takesSent = 0;

// ---------- helpers ----------

static const Activity &currentActivity() {
    return ACTIVITIES[activityIndex];
}

static void setState(RecorderState next, uint32_t now) {
    state = next;
    stateStartedAt = now;
}

static void cancelTake(uint32_t now) {
    logPrintf("RECORDER", "Take of %s cancelled", currentActivity().name);
    sampleCount = 0;
    setState(RecorderState::Idle, now);
}

static void startRecording(uint32_t now) {
    sampleCount = 0;
    setState(RecorderState::Recording, now);
    logPrintf("RECORDER", "Recording %s for %lu ms", currentActivity().name,
              (unsigned long)currentActivity().durationMs);
}

static void finishRecording(uint32_t now) {
    if (sampleCount == 0) {
        logPrintf("RECORDER", "No samples recorded (sensor offline?), take dropped");
        setState(RecorderState::Idle, now);
        return;
    }
    takeNumber++;
    sentCount = 0;
    beginSent = false;
    setState(RecorderState::Sending, now);
    logPrintf("RECORDER", "Take %u: %u samples of %s, sending over serial", takeNumber, sampleCount,
              currentActivity().name);
}

// A few rows per loop() so buttons and the buzzer keep working while sending
static void sendRows(uint32_t now) {
    if (!beginSent) {
        const Activity &activity = currentActivity();
        logPrintf("TAKE", "BEGIN,%u,%s,%d,%u,%d,%s,%s", takeNumber, activity.name, activity.isFall ? 1 : 0,
                  sampleCount, STEP_SAMPLE_INTERVAL_MS, DEVICE_ID, FW_VERSION);
        beginSent = true;
        return;
    }

    uint32_t firstMs = samples[0].timestampMs;
    for (uint8_t i = 0; i < RECORDER_SEND_ROWS_PER_LOOP && sentCount < sampleCount; i++) {
        const MotionSample &s = samples[sentCount];
        logPrintf("DATA", "%u,%u,%lu,%.5f,%.5f,%.5f,%.3f,%.3f,%.3f", takeNumber, sentCount,
                  (unsigned long)(s.timestampMs - firstMs), s.ax, s.ay, s.az, s.gx, s.gy, s.gz);
        sentCount++;
    }

    if (sentCount >= sampleCount) {
        logPrintf("TAKE", "END,%u,%u", takeNumber, sampleCount);
        takesSent++;
        setState(RecorderState::Idle, now);
    }
}

// ---------- public API ----------

bool recorderBegin() {
    size_t bytes = sizeof(MotionSample) * RECORDER_MAX_SAMPLES;
    // PSRAM when the board has it, so the buffer does not take internal RAM
    bool usePsram = psramFound();
    samples = (MotionSample *)(usePsram ? ps_malloc(bytes) : malloc(bytes));
    if (samples == NULL) {
        logPrintf("RECORDER", "ERROR: cannot allocate %u bytes for the sample buffer", (unsigned)bytes);
        return false;
    }
    logPrintf("RECORDER", "Ready: %u activities, up to %d ms per take (%u bytes in %s)",
              (unsigned)ACTIVITY_COUNT, RECORDER_MAX_TAKE_MS, (unsigned)bytes, usePsram ? "PSRAM" : "RAM");
    logPrintf("RECORDER", "Activity: %s", currentActivity().name);
    return true;
}

void recorderUpdate(uint32_t now) {
    uint32_t elapsed = now - stateStartedAt;
    switch (state) {
        case RecorderState::Countdown:
            if (elapsed >= RECORDER_COUNTDOWN_MS) {
                startRecording(now);
            }
            break;
        case RecorderState::Recording:
            if (elapsed >= currentActivity().durationMs || sampleCount >= RECORDER_MAX_SAMPLES) {
                finishRecording(now);
            }
            break;
        case RecorderState::Sending:
            sendRows(now);
            break;
        case RecorderState::Idle:
            break;
    }
}

void recorderAddSample(const MotionSample &sample) {
    if (state != RecorderState::Recording || samples == NULL || sampleCount >= RECORDER_MAX_SAMPLES) {
        return;
    }
    samples[sampleCount++] = sample;
}

void recorderNextPressed(uint32_t now) {
    switch (state) {
        case RecorderState::Idle:
            activityIndex = (activityIndex + 1) % ACTIVITY_COUNT;
            logPrintf("RECORDER", "Activity: %s", currentActivity().name);
            break;
        case RecorderState::Countdown:
        case RecorderState::Recording:
            cancelTake(now);
            break;
        case RecorderState::Sending:
            break;
    }
}

void recorderSelectPressed(uint32_t now) {
    switch (state) {
        case RecorderState::Idle:
            if (samples == NULL) {
                logPrintf("RECORDER", "No sample buffer, cannot record");
                return;
            }
            setState(RecorderState::Countdown, now);
            logPrintf("RECORDER", "Countdown for %s", currentActivity().name);
            break;
        case RecorderState::Countdown:
            cancelTake(now);
            break;
        case RecorderState::Recording:
            // Drop the end of the take: it holds the hand reaching for the button
            while (sampleCount > 0 && (uint32_t)(now - samples[sampleCount - 1].timestampMs) < RECORDER_BUTTON_TRIM_MS) {
                sampleCount--;
            }
            logPrintf("RECORDER", "Stopped early by SELECT");
            finishRecording(now);
            break;
        case RecorderState::Sending:
            break;
    }
}

void recorderGetStatus(uint32_t now, RecorderStatus &status) {
    const Activity &activity = currentActivity();
    uint32_t elapsed = now - stateStartedAt;

    status.state = state;
    status.activity = activity.name;
    status.activityNumber = activityIndex + 1;
    status.activityCount = ACTIVITY_COUNT;
    status.takeDurationMs = activity.durationMs;
    status.remainingMs = 0;
    if (state == RecorderState::Countdown && elapsed < RECORDER_COUNTDOWN_MS) {
        status.remainingMs = RECORDER_COUNTDOWN_MS - elapsed;
    } else if (state == RecorderState::Recording && elapsed < activity.durationMs) {
        status.remainingMs = activity.durationMs - elapsed;
    }
    status.sampleCount = sampleCount;
    status.sentCount = sentCount;
    status.takesSent = takesSent;
    status.bufferReady = samples != NULL;
}

const char *recorderStateName(RecorderState value) {
    switch (value) {
        case RecorderState::Idle:      return "IDLE";
        case RecorderState::Countdown: return "COUNTDOWN";
        case RecorderState::Recording: return "RECORDING";
        case RecorderState::Sending:   return "SENDING";
    }
    return "IDLE";
}
