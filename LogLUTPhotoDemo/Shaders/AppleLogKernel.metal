#include <CoreImage/CoreImage.h>
using namespace metal;

/// Core Image Metal kernels for encoding/decoding Apple Log.
/// Coefficients from Apple Log Profile Whitepaper.
struct AppleLogCoefficients {
    float R0;
    float RI;
    float C;
    float BETA;
    float GAMMA;
    float DELTA;
};

constant AppleLogCoefficients kAppleLogCoefficients = {
    -0.05641088f, // R0
    0.01f,        // RI
    47.28711236f, // C
    0.00964052f,  // BETA
    0.08550479f,  // GAMMA
    0.69336945f   // DELTA
};

static inline float encodeAppleLogChannel(float linearValue,
                                          constant AppleLogCoefficients& coeffs) {
    float x = fmax(linearValue, 0.0f);
    if (x < coeffs.RI) {
        float delta = x - coeffs.R0;
        return coeffs.C * delta * delta;
    } else {
        return coeffs.GAMMA * log2(x + coeffs.BETA) + coeffs.DELTA;
    }
}

static inline float decodeAppleLogChannel(float logValue,
                                          constant AppleLogCoefficients& coeffs) {
    float y = clamp(logValue, 0.0f, 1.0f);
    // Calculate cutoff point in Log domain where the parabolic and log segments meet
    // At x = RI, y = C * (RI - R0)^2
    float cutoff = coeffs.C * (coeffs.RI - coeffs.R0) * (coeffs.RI - coeffs.R0);
    
    if (y < cutoff) {
        return sqrt(y / coeffs.C) + coeffs.R0;
    } else {
        return exp2((y - coeffs.DELTA) / coeffs.GAMMA) - coeffs.BETA;
    }
}

extern "C" { namespace coreimage {

[[ stitchable ]]
float4 appleLogEncodeKernelDefault(sample_t s) {
    float3 encoded = float3(encodeAppleLogChannel(s.r, kAppleLogCoefficients),
                            encodeAppleLogChannel(s.g, kAppleLogCoefficients),
                            encodeAppleLogChannel(s.b, kAppleLogCoefficients));
    return float4(encoded, s.a);
}

[[ stitchable ]]
float4 appleLogDecodeKernelDefault(sample_t s) {
    float3 decoded = float3(decodeAppleLogChannel(s.r, kAppleLogCoefficients),
                            decodeAppleLogChannel(s.g, kAppleLogCoefficients),
                            decodeAppleLogChannel(s.b, kAppleLogCoefficients));
    // Clamp decoded linear values to valid range (0 to ~65504 for half float)
    return float4(clamp(decoded, 0.0f, 65504.0f), s.a);
}

}} // namespace coreimage
