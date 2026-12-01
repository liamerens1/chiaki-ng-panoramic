// Panoramic: non-linear horizontal stretch for showing a 16:9 stream on a wider screen.
// The stretch is center_stretch at the centre of the screen, grows smoothly away from it
// and levels off towards the edges, while the screen edges still map exactly onto the
// source edges. The vertical axis is untouched. See PANORAMIC.md for the maths.
//
// This is the fixed curve. PanoramicAdaptive.glsl adapts it to the picture content and
// falls back to exactly this curve when there is nothing to adapt to; this shader is
// used when the adaptive one is unavailable.
//
// Hooks OUTPUT, after libplacebo has stretched the image linearly over the full target,
// so the sample position is remapped relative to that linearly stretched image.

//!PARAM center_stretch
//!DESC Horizontal stretch at the screen centre (1.0 = undistorted)
//!TYPE DYNAMIC float
//!MINIMUM 0.5
//!MAXIMUM 2.5
1.18

//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Panoramic non-linear stretch

vec4 hook()
{
    vec2 pos = HOOKED_pos;
    // How much wider the output is than the source (1.344 for 16:9 on 3440x1440)
    float r = (target_size.x / target_size.y) / (input_size.x / input_size.y);
    if (r <= 1.001)
        return HOOKED_tex(pos);

    // s'(X) = k + (2 - 2k) * smoothstep(|X|) stays positive while c > r/2,
    // at c = r it is a plain linear stretch
    float c = clamp(center_stretch, 0.5 * r + 0.02, r);
    float k = r / c;
    float x = pos.x * 2.0 - 1.0;
    float v = abs(x);
    float s = sign(x) * (k * v + (2.0 - 2.0 * k) * (v * v * v - 0.5 * v * v * v * v));
    return HOOKED_tex(vec2(s * 0.5 + 0.5, pos.y));
}
