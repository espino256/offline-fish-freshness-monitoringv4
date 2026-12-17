
#pragma once
#include <math.h>

// AquaSense experimental LED classification.
// Not a validated food-safety determination.

// Current supported calibration range.
constexpr float LED_MIN_PH = 4.00f;
constexpr float LED_MAX_PH = 7.00f;

constexpr float FRESH_LIMIT = 6.50f;
constexpr float SPOILED_LIMIT = 7.20f;

inline const char* experimentalFreshnessLED(float ph) {

  // Reject invalid or unsupported measurements.
  if (!isfinite(ph)) {
    return "INCONCLUSIVE";
  }

  // Preserve the calibrated measurement range.
  if (ph < LED_MIN_PH || ph > LED_MAX_PH) {
    return "INCONCLUSIVE";
  }

  // Experimental fresh classification.
  if (ph < FRESH_LIMIT) {
    return "FRESH";
  }

  // Experimental moderate classification.
  if (ph < SPOILED_LIMIT) {
    return "MODERATE";
  }

  // Requires an extended, validated calibration range.
  return "SPOILED";
}
