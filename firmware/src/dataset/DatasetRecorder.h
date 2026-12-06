#ifndef DATASET_RECORDER_H
#define DATASET_RECORDER_H

#include <Arduino.h>
#include "sensors/Motion.h"

// Records labelled takes of 50 Hz motion data for the AI training dataset.
// Used only when DATASET_RECORDING_ENABLED is true in secrets.h; the device
// then runs without BLE / Wi-Fi / MQTT.
//
// A take: NEXT picks the activity, SELECT starts a countdown, the take is
// recorded into RAM for the activity's duration and then sent over USB serial
// (so the serial port never slows down the sampling). On the PC,
// ai/src/ml/scripts/record_dataset.py saves every take as a CSV file.
//
// Serial lines (through logPrintf, so each has the "[  12345 ms] " prefix):
//   [TAKE] BEGIN,<take>,<activity>,<is_fall>,<samples>,<sample_interval_ms>,<device_id>,<fw_version>
//   [DATA] <take>,<sample>,<t_ms>,<ax>,<ay>,<az>,<gx>,<gy>,<gz>
//   [TAKE] END,<take>,<samples>
// ax..az in g (gravity included), gx..gz in deg/s, t_ms from the first sample.

enum class RecorderState {
    Idle,        // choosing the activity
    Countdown,   // RECORDER_COUNTDOWN_MS before the take
    Recording,   // samples go into the RAM buffer
    Sending      // the take is written to serial
};

struct RecorderStatus {
    RecorderState state;
    const char *activity;
    uint8_t activityNumber;     // 1..activityCount
    uint8_t activityCount;
    uint32_t takeDurationMs;
    uint32_t remainingMs;       // countdown or recording time left
    uint16_t sampleCount;       // samples in the current take
    uint16_t sentCount;         // rows already sent (Sending)
    uint16_t takesSent;         // since power-on
    bool bufferReady;           // false if the sample buffer could not be allocated
};

bool recorderBegin();
void recorderUpdate(uint32_t now);              // call on every loop()
void recorderAddSample(const MotionSample &sample);

// Idle: NEXT = next activity, SELECT = start.
// Countdown: any button cancels.
// Recording: SELECT stops early and keeps the take, NEXT discards it.
void recorderNextPressed(uint32_t now);
void recorderSelectPressed(uint32_t now);

void recorderGetStatus(uint32_t now, RecorderStatus &status);
const char *recorderStateName(RecorderState state);

#endif
