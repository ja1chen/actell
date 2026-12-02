#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// 在发光眼部层叠加 CRT 横向扫描线，通过调制预乘 Alpha 还原暗屏磷光质感
[[ stitchable ]] half4 mascotCRTScanlines(
    float2 position,
    SwiftUI::Layer layer,
    float pitch,
    float strength
) {
    half4 color = layer.sample(position);
    if (color.a <= 0.001h) {
        return color;
    }

    float wave = 0.5 + 0.5 * sin(position.y * (6.2831853 / max(pitch, 1.0)));
    float scanFactor = 1.0 - strength * (1.0 - wave);

    return color * half(scanFactor);
}
