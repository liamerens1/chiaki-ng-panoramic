# Panoramic video mode

Panoramic is a fourth video mode next to Normal, Stretch and Zoom. It fills an ultrawide
screen (for example 3440×1440, 21:9) with the console's 16:9 stream **without cropping
anything**, and puts the unavoidable extra stretch where it is least visible:

- **Content-aware:** every frame, flat parts of the picture (sky, road, water, plain
  walls) take most of the extra width, while detailed parts (characters, cars, buildings,
  signs, HUD elements) stay close to their real proportions. The stretch follows the
  picture while the camera pans and resets on scene cuts.
- **Centre first:** the middle of the screen, where you look most of the time, is never
  stretched more than the strength slider allows, whatever the content.

The vertical axis is untouched. chiaki-ng's own menus and stats are drawn on top
afterwards and are never warped.

## Using it

- **Stream menu**: open it (Ctrl+O, or your controller shortcut) and press **Panoramic**
  (between Zoom and Stretch). A slider appears next to it to set the strength live.
- **Keyboard**: **Ctrl+P** toggles between Panoramic and Normal while a stream is shown
  (like Ctrl+S for Stretch and Ctrl+Z for Zoom).
- **Start in Panoramic**: Settings → Video → Window Type → *Panoramic*. The stream
  then opens fullscreen in Panoramic mode.

The strength is saved (`panoramic_center_stretch` in chiaki-ng's settings file) and
used again the next time you stream.

## Tuning

The slider sets the **centre stretch** `c`: how much the picture is widened at the
centre of the screen when there is nothing to adapt to. 1.00 means the centre is
undistorted. Content adaptation only ever *lowers* the centre stretch below this value
(to protect detail there); the extra width it saves goes to flat areas further out.

Baseline curve (what you get on a picture with uniform detail) at 3440×1440 with a 16:9
stream (`r` = 1.344, see below):

| Centre stretch `c` | Edge stretch | Feel |
| ------------------ | ------------ | ---- |
| 1.34               | 1.35×        | Same as Stretch (linear) |
| 1.25               | 1.45×        | Mild |
| **1.18 (default)** | **1.56×**    | Centre looks natural, edges moderately wider |
| 1.10               | 1.73×        | Strong |
| 1.00               | 2.05×        | Centre perfect, edges clearly stretched |

On real scenes the stretch moves around this baseline: an empty sky or road near the
edge may take up to about 2×, a car or character there much less.

Judge it in motion, not on a still frame: camera pans and driving show the stretch much
more than a static scene.

## The maths

### Baseline curve

Work in normalised horizontal screen coordinates `X ∈ [-1, 1]` (0 = screen centre).

- `r` = display aspect ÷ source aspect. 3440/1440 ÷ 16/9 ≈ **1.344**.
- `c` = centre stretch (the slider), `k = r / c`.
- Source sample position: **`s(X) = sign(X) · (k·v + (2 − 2k)·(v³ − v⁴/2))`**, `v = |X|`,
  so `s'(X) = k + (2 − 2k)·smoothstep(v)` with `smoothstep(v) = 3v² − 2v³`.

Properties:

- `s(±1) = ±1`: the screen edges map exactly onto the source edges. Nothing is cropped.
- The local stretch is `r / s'(X)`: `c` at the centre, `r / (2 − k)` at the edges, and it
  levels off towards the edges instead of peaking there.
- `c = r` gives `k = 1`, `s = X`: plain linear stretch, identical to Stretch.
- The mapping is monotonic while `s'` stays positive, i.e. **`c > r/2`**. The shaders
  clamp `c` to `[r/2 + 0.02, r]`.
- If the screen is not wider than the source (`r ≤ 1`), the image passes through
  unchanged.

### Content adaptation

The source picture is split into 128 vertical bins. Each bin `i` gets a share `eᵢ` of the
extra width; its local stretch is `1 + eᵢ`, and the shares add up to `128 · (r − 1)`, so
the result always exactly fills the screen.

1. **Detail per bin:** the average of `√max(|∂L/∂x| − 0.01, 0) + ½·√max(|∂L/∂y| − 0.01, 0)`
   over 72 rows, where `L` is luma. Horizontal detail is what horizontal stretching visibly
   changes; vertical detail counts half, so outlines of smooth round shapes (a sun, a
   face) still count. The 0.01 floor ignores gentle gradients and compression noise.
2. **Motion:** the bin's column brightness profile is matched against the previous frame
   in three overlapping windows (left, centre, right). The best shift per window gives a
   smooth sideways motion field, and the importance from earlier frames is moved along it
   before being blended with the new frame. Protection therefore follows a car or
   character across the screen during a pan instead of lagging behind it. A frame that
   matches nothing is treated as a scene cut and starts fresh.
3. **Importance:** smoothed across neighbouring bins and over time; then 80 % of the
   flattest bin's value is subtracted as the frame's noise or grain level.
4. **Allocation:** `eᵢ ∝ wᵢ · ((1 + S) / (relᵢ + S))^a`, where `wᵢ` is the baseline curve's
   extra stretch at that bin, `relᵢ` the importance relative to the frame average,
   `S = 0.25` and `a` the adaptivity (1.0). Each bin's share is capped: in the centre zone
   at the baseline, further out at up to 4× the baseline, overall at `3 · (r − 1)`. Excess
   from capped bins is redistributed to the others ("water-filling").
5. **Smoothing:** the shares are smoothed across bins and over time, so the stretch never
   changes abruptly, then turned into an output → source lookup table.

With uniform detail all `relᵢ` are equal and the result is exactly the baseline curve.

## How it works

libplacebo renders the stream exactly as in Stretch mode: scaled linearly to the full
window. A user shader, [`gui/res/shaders/PanoramicAdaptive.glsl`](gui/res/shaders/PanoramicAdaptive.glsl),
then runs at libplacebo's `OUTPUT` hook stage (after colour conversion, before
dithering) in four passes:

1. **Column analysis** (compute): detail and brightness profile per source column.
2. **Motion estimate** (compute): sideways shift since the previous frame.
3. **Solve** (compute, one work group): the steps above, ending in a lookup table.
4. **Remap**: resamples every output pixel through the lookup table.

State is kept between frames in a GPU storage buffer, so nothing is read back to the
CPU. The strength is a dynamic shader parameter, updated every frame from the slider
without recompiling the shader.

- The hook only exists in the render parameters in Panoramic mode. Normal, Stretch and
  Zoom render exactly as before. It works together with the FSR/FSRCNNX spatial
  upscalers, which run at an earlier stage.
- If the shader can't run on the GPU, libplacebo disables it and chiaki-ng falls back to
  [`PanoramicStretch.glsl`](gui/res/shaders/PanoramicStretch.glsl), the baseline curve as a
  single pass, and logs a warning.
- Cost, measured at 3440×1440: about 0.17 ms of GPU time per frame (the baseline curve
  alone: about 0.05 ms).

The image is resampled twice (the linear upscale, then the remap). If that looks
visibly soft, a single-pass remap from the source resolution is a possible next step.

## Testing checklist

1. Normal, Stretch and Zoom look and behave exactly as before.
2. Panoramic fills the screen; the centre looks natural at 1.18.
3. Flat areas (sky, road) take visibly more stretch than characters and cars, and that
   protection follows them during camera pans without wobbling.
4. A scene cut (camera change, menu) settles within a few frames.
5. The slider changes the strength live, and the value survives a restart.
6. Ctrl+P toggles Panoramic ↔ Normal.
7. Window mode (not fullscreen) and resizing still look right.
8. The stream menu, stats overlay and on-screen messages are not warped.
9. Latency: compare the `render_image` / `render_work` timings chiaki-ng logs (verbose
   logging) between Stretch and Panoramic. They should be the same within noise.
10. Play 20+ minutes of a third-person game with camera pans or driving at 1.10, 1.18 and
    1.25 and judge motion comfort.
