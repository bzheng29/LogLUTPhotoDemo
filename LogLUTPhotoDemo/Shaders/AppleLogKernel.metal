#include <CoreImage/CoreImage.h>

/// Metal kernel skeleton that maps Apple Wide Gamut linear samples into Apple Log.
/// Provide the true coefficient values from Apple's whitepaper before shipping.

extern "C" { namespace coreimage {

static inline float encodeAppleLog2Channel(float value) {
    const float R0 = -0.05641088f;
    const float RI = 0.01f;
    const float C = 47.28711236f;
    const float BETA = 0.00964052f;
    const float GAMMA = 0.08550479f;
    const float DELTA = 0.69336945f;

    float clamped = fmax(value, 0.0f);
    if (clamped < RI) {
        float delta = clamped - R0;
        return C * delta * delta;
    }
    return GAMMA * log2(clamped + BETA) + DELTA;
}

// Convenience entry point that uses baked-in defaults.
float4 appleLogEncodeKernelDefault(sample_t s) {
    float3 encoded;
    encoded.r = encodeAppleLog2Channel(s.r);
    encoded.g = encodeAppleLog2Channel(s.g);
    encoded.b = encodeAppleLog2Channel(s.b);
    return float4(clamp(encoded, 0.0f, 1.0f), s.a);
}

}} // namespace coreimage
