# Panoramic video mode

Panoramic is a fourth video mode next to Normal, Stretch and Zoom. It fills an ultrawide
screen (for example 3440×1440, 21:9) with the console's 16:9 stream **without cropping
anything and without stretching the middle of the picture much**. The stretch is small
in the centre, where you look most of the time, and grows towards the left and right
edges, where it's less noticeable.

The vertical axis is untouched. HUD elements near the edges get wider; chiaki-ng's own
menus and stats are drawn on top afterwards and are never warped.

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
centre of the screen. 1.00 means the centre is undistorted. The edges then take up the
rest of the width.

Reference values at 3440×1440 with a 16:9 stream (`r` = 1.344, see below):

| Centre stretch `c` | Edge stretch | Feel |
| ------------------ | ------------ | ---- |
| 1.34               | 1.34×        | Same as Stretch (linear) |
| 1.25               | 1.58×        | Mild |
| **1.18 (default)** | **1.86×**    | Gentle: centre looks natural, edges noticeably wider |
| 1.10               | 2.41×        | Strong |
| 1.00               | 4.30×        | Centre perfect, edges heavily smeared |

Start at the default and judge it in motion, not on a still frame: camera pans and
driving show the edge stretch much more than a static scene. Lower values keep the
centre more natural at the cost of the edges.

The slider goes from 1.00 to 1.34. On a wider screen than 21:9 (for example 32:9,
`r` = 2.0) values above 1.34 would be meaningful but the slider stops there; any value
at or above `r` is plain linear stretch.

## The maths

Work in normalised horizontal screen coordinates `X ∈ [-1, 1]` (0 = screen centre).

- `r` = display aspect ÷ source aspect. 3440/1440 ÷ 16/9 ≈ **1.344**.
- `c` = desired horizontal stretch at the centre (the slider).
- `k = r / c`.
- Source sample position: **`s = k·X + (1 − k)·X³`**, also in `[-1, 1]`.

Properties:

- `s(±1) = ±1`: the screen edges map exactly onto the source edges. Nothing is cropped.
- `s(0) = 0` and `s'(0) = k`, so the local stretch at the centre is `r / k = c`.
- At the edges `s'(±1) = 3 − 2k`, so the local stretch there is `r / (3 − 2r/c)`.
- `c = r` gives `k = 1`, `s = X`: plain linear stretch, identical to Stretch.
- The mapping is monotonic only while `s'(±1) > 0`, i.e. **`c > 2r/3`** (≈ 0.896 at
  21:9). The shader clamps `c` to `[2r/3 + 0.02, r]`.
- If the screen is not wider than the source (`r ≤ 1`), the image passes through
  unchanged.

## How it works

libplacebo renders the stream exactly as in Stretch mode: scaled linearly to the full
window. A small user shader, [`gui/res/shaders/PanoramicStretch.glsl`](gui/res/shaders/PanoramicStretch.glsl),
is then attached at libplacebo's `OUTPUT` hook stage (after colour conversion, before
dithering) and re-samples each row with `s(X)`. Because the linear stretch already maps
source edges to screen edges, `s` can be used directly as the sample position in the
stretched image.

- `r` is computed in the shader from the output size and the source size, so it adapts
  to window mode, resizes and 720p/1080p streams.
- `c` is a dynamic shader parameter (`center_stretch`), updated every frame from the
  slider without recompiling the shader.
- The hook only exists in the render parameters in Panoramic mode. Normal, Stretch and
  Zoom render exactly as before. It works together with the FSR/FSRCNNX spatial
  upscalers, which run at an earlier stage.
- Cost: one extra full-screen pass with one bilinear texture lookup per pixel.

The image is resampled twice (the linear upscale, then the remap). If that looks
visibly soft, a single-pass remap from the source resolution is the planned next step.

## Testing checklist

1. Normal, Stretch and Zoom look and behave exactly as before.
2. Panoramic fills the screen; the centre looks natural at 1.18.
3. The slider changes the strength live, and the value survives a restart.
4. Ctrl+P toggles Panoramic ↔ Normal.
5. Window mode (not fullscreen) and resizing still look right.
6. The stream menu, stats overlay and on-screen messages are not warped.
7. Latency: compare the `render_image` / `render_work` timings chiaki-ng logs (verbose
   logging) between Stretch and Panoramic. They should be the same within noise.
8. Play 20+ minutes of a third-person game with camera pans or driving at 1.10, 1.18 and
   1.25 and judge motion comfort.
