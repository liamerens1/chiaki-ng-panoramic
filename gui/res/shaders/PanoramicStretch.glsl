// Panoramic: non-linear horizontal stretch for showing a 16:9 stream on a wider screen.
// The stretch is center_stretch at the centre of the screen and grows towards the edges,
// while the screen edges still map exactly onto the source edges. The vertical axis is
// untouched. See PANORAMIC.md for the maths.
//
// Hooks OUTPUT, after libplacebo has stretched the image linearly over the full target,
// so the sample position is remapped relative to that linearly stretched image.

//!PARAM center_stretch
//!DESC Horizontal stretch at the screen centre (1.0 = undistorted)
//!TYPE DYNAMIC float
//!MINIMUM 0.9
//!MAXIMUM 2.5
1.18

//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Panoramic non-linear stretch

vec4 hook()
{
    vec2 pos = HOOKED_pos;
    // How much wider the output is than the source (1.344 for 16:9 on 3440x1440)
    float r = (HOOKED_size.x / HOOKED_size.y) / (input_size.x / input_size.y);
    if (r <= 1.001)
        return HOOKED_tex(pos);

    // Below 2r/3 the mapping is no longer monotonic, at r it is a plain linear stretch
    float c = clamp(center_stretch, 2.0 * r / 3.0 + 0.02, r);
    float k = r / c;
    float x = pos.x * 2.0 - 1.0;
    float s = k * x + (1.0 - k) * x * x * x;
    return HOOKED_tex(vec2(s * 0.5 + 0.5, pos.y));
}
