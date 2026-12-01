// Panoramic, content-aware: fills a screen wider than the stream (e.g. 16:9 on 21:9) by
// stretching the parts of the picture where stretching is least visible, such as sky,
// road and flat walls, and keeping detailed parts (people, cars, signs, HUD) close to
// their real proportions. See PANORAMIC.md.
//
// Every frame, per column of the source picture:
//   1. analysis: measure horizontal detail (stretching a column without horizontal
//      detail is invisible) and a brightness profile used for motion estimation;
//   2. motion:   estimate how far the picture moved sideways since the last frame, so
//      the importance map follows the content during camera pans instead of lagging;
//   3. solve:    smooth the importance over space and time and turn it into a
//      horizontal mapping. Without detail information it is exactly the fixed
//      Panoramic curve (centre stretch center_stretch, edges stretched more);
//   4. remap:    resample the linearly stretched image through that mapping.
//
// Hooks OUTPUT, after libplacebo has stretched the image linearly over the full target.
// State is kept between frames in the pano_state storage buffer.

//!PARAM center_stretch
//!DESC Horizontal stretch at the screen centre before content adaptation (1.0 = undistorted)
//!TYPE DYNAMIC float
//!MINIMUM 0.5
//!MAXIMUM 2.5
1.18

//!PARAM adaptivity
//!DESC How strongly the stretch follows the picture content (0 = fixed curve)
//!TYPE DYNAMIC float
//!MINIMUM 0.0
//!MAXIMUM 2.0
1.0

//!PARAM debug_overlay
//!DESC Draw the local stretch graph and source column grid
//!TYPE DEFINE
//!MINIMUM 0
//!MAXIMUM 1
0

//!BUFFER pano_state
//!VAR float pano_valid
//!VAR float pano_cut
//!VAR float pano_shift[3]
//!VAR float pano_prof[512]
//!VAR float pano_prev_prof[512]
//!VAR float pano_energy[512]
//!VAR float pano_sad[243]
//!VAR float pano_imp[128]
//!VAR float pano_excess[128]
//!VAR float pano_map[513]
//!STORAGE

//!HOOK OUTPUT
//!BIND HOOKED
//!BIND pano_state
//!SAVE PANO_ANALYSIS
//!WIDTH 512
//!HEIGHT 1
//!COMPUTE 64 1
//!DESC Panoramic: column analysis

#define NP 512
#define ROWS 72
// Luma difference between neighbouring source pixels that counts as no detail
#define NOISE_FLOOR 0.01
// Weight of vertical detail relative to horizontal detail
#define VERTICAL_WEIGHT 0.5

float pano_luma(vec3 c)
{
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

void hook()
{
    int j = int(gl_GlobalInvocationID.x);
    float r = (target_size.x / target_size.y) / (input_size.x / input_size.y);
    if (j >= NP || r <= 1.001)
        return;

    // One source pixel, in the normalised coordinates of the stretched image
    vec2 d = 1.0 / input_size;
    float lsum = 0.0;
    float esum = 0.0;
    for (int k = 0; k < 2; k++) {
        float x = (float(j) + 0.25 + 0.5 * float(k)) / float(NP);
        for (int i = 0; i < ROWS; i++) {
            float y = (float(i) + 0.5) / float(ROWS);
            float a = pano_luma(HOOKED_tex(vec2(x, y)).rgb);
            float b = pano_luma(HOOKED_tex(vec2(x + d.x, y)).rgb);
            float c = pano_luma(HOOKED_tex(vec2(x, y + d.y)).rgb);
            lsum += a;
            // Horizontal detail is what stretching visibly changes; vertical detail
            // counts less, but keeps outlines such as round shapes from being treated
            // as flat. Gradients and compression noise below the floor are ignored, and
            // sqrt keeps a few hard edges from outweighing texture everywhere else.
            esum += sqrt(max(abs(b - a) - NOISE_FLOOR, 0.0)) +
                    VERTICAL_WEIGHT * sqrt(max(abs(c - a) - NOISE_FLOOR, 0.0));
        }
    }
    pano_prof[j] = lsum / float(2 * ROWS);
    pano_energy[j] = esum / float(2 * ROWS);
}

//!HOOK OUTPUT
//!BIND pano_state
//!SAVE PANO_MOTION
//!WIDTH 243
//!HEIGHT 1
//!COMPUTE 81 1
//!DESC Panoramic: motion estimate

#define NP 512
#define MAXS 40
#define NS 81
#define WSTEP 160
#define WLEN 192

void hook()
{
    int id = int(gl_GlobalInvocationID.x);
    float r = (target_size.x / target_size.y) / (input_size.x / input_size.y);
    if (id >= 3 * NS || r <= 1.001)
        return;

    // Window w of the brightness profile, compared against last frame's profile
    // moved by s columns: content that moved right by s has cur[j] == prev[j - s]
    int w = id / NS;
    int s = id - w * NS - MAXS;
    int j0 = max(w * WSTEP, s);
    int j1 = min(w * WSTEP + WLEN, NP + s);
    if (j1 - j0 < 64) {
        pano_sad[id] = 1e6;
        return;
    }

    float n = float(j1 - j0);
    float ma = 0.0;
    float mb = 0.0;
    for (int j = j0; j < j1; j++) {
        ma += pano_prof[j];
        mb += pano_prev_prof[j - s];
    }
    ma /= n;
    mb /= n;

    // Mean absolute difference of the zero-mean profiles (robust to fades)
    float sad = 0.0;
    for (int j = j0; j < j1; j++)
        sad += abs((pano_prof[j] - ma) - (pano_prev_prof[j - s] - mb));
    pano_sad[id] = sad / n;
}

//!HOOK OUTPUT
//!BIND pano_state
//!SAVE PANO_SOLVE
//!WIDTH 128
//!HEIGHT 1
//!COMPUTE 128 1
//!DESC Panoramic: solve mapping

#define NP 512
#define NB 128
#define NM 512
#define MAXS 40
#define NS 81
#define VALID 7531.0

// Importance relative to the frame average that still gets about half the stretch
#define SOFTNESS 0.25
// Share of the flattest column's detail treated as the frame's noise level
#define BASE_SHARE 0.8
// Half-width (in |2u - 1|) of the centre zone that is never stretched beyond the fixed
// curve (a third-person player character is usually in it, and plain clothing reads as
// flat), and how many times the fixed curve's extra stretch flat areas may take towards
// the edges
#define CENTRE_ZONE 0.45
#define EDGE_EXTRA 3.0
// Exponential smoothing per frame for the importance map and the stretch profile
#define IMP_RATE 0.3
#define EXCESS_RATE 0.35
// Mean profile difference above which the picture is treated as a new scene
#define CUT_LEVEL 0.045
// Minimum motion match confidence before a shift is trusted
#define MIN_CONF 0.2

// One thread per column bin; serial steps run on thread 0
shared float s_imp[NB];
shared float s_val[NB];
shared float s_ex[NB];
shared float s_edge[NB + 1];
shared float s_cap[NB];
shared bool s_capped[NB];
shared bool s_fresh;
shared bool s_cut;
shared vec3 s_shift;
shared float s_scalar;
shared float s_base;

// Fixed Panoramic curve in output space, X in [-1, 1], v = |X|:
// s(X) = sign(X) * (k v + (2 - 2k)(v^3 - v^4 / 2)), local stretch r / s'(X)
float prior_s(float k, float v)
{
    return k * v + (2.0 - 2.0 * k) * (v * v * v - 0.5 * v * v * v * v);
}

float prior_ds(float k, float v)
{
    return k + (2.0 - 2.0 * k) * (3.0 * v * v - 2.0 * v * v * v);
}

// Local stretch of the fixed curve at normalised source position u
float prior_stretch(float r, float k, float u)
{
    float target = abs(2.0 * u - 1.0);
    float v = target;
    for (int it = 0; it < 8; it++)
        v = clamp(v - (prior_s(k, v) - target) / prior_ds(k, v), 0.0, 1.0);
    return r / prior_ds(k, v);
}

// Sideways motion (in normalised source units) at u, interpolated between the
// three motion windows centred at 96, 256 and 416 of 512 columns
float shift_at(float u, vec3 d)
{
    const float c0 = 96.0 / 512.0;
    const float c2 = 416.0 / 512.0;
    if (u <= c0)
        return d.x;
    if (u <= 0.5)
        return mix(d.x, d.y, (u - c0) / (0.5 - c0));
    if (u <= c2)
        return mix(d.y, d.z, (u - 0.5) / (c2 - 0.5));
    return d.z;
}

void hook()
{
    int i = int(gl_LocalInvocationID.x);
    float r = (target_size.x / target_size.y) / (input_size.x / input_size.y);
    if (r <= 1.001)
        return;
    float c = clamp(center_stretch, 0.5 * r + 0.02, r);
    float k = r / c;
    float adapt = clamp(adaptivity, 0.0, 2.0);
    float u = (float(i) + 0.5) / float(NB);
    float total = float(NB) * (r - 1.0);
    float cap = 3.0 * (r - 1.0);

    // 1. Is there usable state from earlier frames?
    if (i == 0)
        s_fresh = pano_valid != VALID;
    barrier();
    if (isnan(pano_excess[i]) || isinf(pano_excess[i]) || isnan(pano_imp[i]) || isinf(pano_imp[i]))
        s_fresh = true;
    barrier();

    // 2. Motion per window: best match, refined to a fraction of a column
    if (i == 0) {
        vec3 d = vec3(0.0);
        bool cut = s_fresh;
        if (!cut) {
            float worst_best = 0.0;
            for (int w = 0; w < 3; w++) {
                float best = 1e9;
                int bi = MAXS;
                float sum = 0.0;
                float cnt = 0.0;
                for (int s = 0; s < NS; s++) {
                    float v = pano_sad[w * NS + s];
                    if (v < best) {
                        best = v;
                        bi = s;
                    }
                    if (v < 1e5) {
                        sum += v;
                        cnt += 1.0;
                    }
                }
                worst_best = max(worst_best, best);
                float conf = 1.0 - best / max(sum / max(cnt, 1.0), 1e-5);
                if (bi > 0 && bi < NS - 1 && conf > MIN_CONF) {
                    float a = pano_sad[w * NS + bi - 1];
                    float b = pano_sad[w * NS + bi + 1];
                    float den = a - 2.0 * best + b;
                    float off = den > 1e-7 ? clamp(0.5 * (a - b) / den, -0.5, 0.5) : 0.0;
                    d[w] = (float(bi - MAXS) + off) / float(NP);
                }
            }
            cut = worst_best > CUT_LEVEL;
        }
        s_shift = d;
        s_cut = cut;
    }
    barrier();

    // 3. Importance of this bin, followed along the motion and smoothed over time
    float raw = 0.25 * (pano_energy[4 * i] + pano_energy[4 * i + 1] +
                        pano_energy[4 * i + 2] + pano_energy[4 * i + 3]);
    float up = u - shift_at(u, s_shift);
    bool have_prev = !s_cut && up >= 0.0 && up <= 1.0;
    float imp = raw;
    float excess_prev = 0.0;
    if (have_prev) {
        float f = clamp(up * float(NB) - 0.5, 0.0, float(NB - 1));
        int i0 = int(floor(f));
        int i1 = min(i0 + 1, NB - 1);
        float fr = f - float(i0);
        imp = mix(mix(pano_imp[i0], pano_imp[i1], fr), raw, IMP_RATE);
        excess_prev = mix(pano_excess[i0], pano_excess[i1], fr);
    }
    // Everything below reads the previous state through these locals only
    barrier();
    s_imp[i] = imp;
    barrier();

    // 4. Spatial smoothing of the importance, so the stretch changes gradually
    float acc = 0.0;
    float wsum = 0.0;
    for (int o = -4; o <= 4; o++) {
        float wt = exp(-float(o * o) / (2.0 * 1.5 * 1.5));
        acc += wt * s_imp[clamp(i + o, 0, NB - 1)];
        wsum += wt;
    }
    s_val[i] = acc / wsum;
    barrier();
    if (i == 0) {
        float m = 0.0;
        float lowest = 1e9;
        for (int j = 0; j < NB; j++) {
            m += s_val[j];
            lowest = min(lowest, s_val[j]);
        }
        s_scalar = m / float(NB) + 1e-4;
        // Detail every column shares (film grain, compression noise, uniform texture)
        // says nothing about where stretching shows, so most of it is discounted
        s_base = BASE_SHARE * lowest;
    }
    barrier();

    // 5. Share out the extra width: the fixed curve says where stretch is acceptable,
    // the importance scales that down for detailed columns and up for flat ones.
    // With uniform importance this reproduces the fixed curve exactly.
    float w = max(prior_stretch(r, k, u) - 1.0, 0.1 * (r - 1.0));
    float rel = max(s_val[i] - s_base, 0.0) / s_scalar;
    float g = pow((1.0 + SOFTNESS) / (rel + SOFTNESS), adapt);
    float a = w * g;
    // The centre, where the eye mostly is, never gets more stretch than the fixed
    // curve gives it; towards the edges flat areas may take several times more
    float z = smoothstep(CENTRE_ZONE, 1.0, abs(2.0 * u - 1.0));
    float bin_cap = min(cap, w * (1.0 + EDGE_EXTRA * z));
    barrier();
    s_val[i] = a;
    s_cap[i] = bin_cap;
    s_capped[i] = false;
    barrier();

    // 6. Water-filling: no bin takes more than its cap, the rest is redistributed
    if (i == 0) {
        for (int it = 0; it < 16; it++) {
            float budget = total;
            float sa = 0.0;
            for (int j = 0; j < NB; j++) {
                if (s_capped[j])
                    budget -= s_cap[j];
                else
                    sa += s_val[j];
            }
            float scale = sa > 0.0 ? budget / sa : 0.0;
            bool changed = false;
            for (int j = 0; j < NB; j++) {
                if (!s_capped[j] && s_val[j] * scale > s_cap[j]) {
                    s_capped[j] = true;
                    changed = true;
                }
            }
            s_scalar = scale;
            if (!changed)
                break;
        }
    }
    barrier();
    s_ex[i] = s_capped[i] ? bin_cap : min(a * s_scalar, bin_cap);
    barrier();

    // 7. Smooth the stretch profile itself, then over time along the motion
    acc = 0.0;
    wsum = 0.0;
    for (int o = -6; o <= 6; o++) {
        float wt = exp(-float(o * o) / (2.0 * 2.0 * 2.0));
        acc += wt * s_ex[clamp(i + o, 0, NB - 1)];
        wsum += wt;
    }
    float ex = acc / wsum;
    if (have_prev)
        ex = mix(excess_prev, ex, EXCESS_RATE);
    s_val[i] = ex;
    barrier();
    if (i == 0) {
        float sum_ex = 0.0;
        for (int j = 0; j < NB; j++)
            sum_ex += s_val[j];
        s_scalar = sum_ex > 0.0 ? total / sum_ex : -1.0;
    }
    barrier();
    ex = s_scalar > 0.0 ? s_val[i] * s_scalar : r - 1.0;

    // 8. Store the state and build the cumulative output position of each bin edge
    pano_imp[i] = imp;
    pano_excess[i] = ex;
    s_val[i] = 1.0 + ex;
    barrier();
    if (i == 0) {
        s_edge[0] = 0.0;
        for (int j = 0; j < NB; j++)
            s_edge[j + 1] = s_edge[j] + s_val[j];
    }
    barrier();

    // 9. Invert into an output -> source lookup table, 4-5 entries per thread
    float inv = 1.0 / s_edge[NB];
    for (int m = i; m <= NM; m += NB) {
        float x = float(m) / float(NM);
        int lo = 0;
        int hi = NB;
        while (hi - lo > 1) {
            int mid = (lo + hi) / 2;
            if (s_edge[mid] * inv <= x)
                lo = mid;
            else
                hi = mid;
        }
        float e0 = s_edge[lo] * inv;
        float e1 = s_edge[lo + 1] * inv;
        float src = (float(lo) + clamp((x - e0) / max(e1 - e0, 1e-9), 0.0, 1.0)) / float(NB);
        pano_map[m] = m == 0 ? 0.0 : (m == NM ? 1.0 : src);
    }

    for (int j = i; j < NP; j += NB)
        pano_prev_prof[j] = pano_prof[j];
    if (i == 0) {
        pano_shift[0] = s_shift.x;
        pano_shift[1] = s_shift.y;
        pano_shift[2] = s_shift.z;
        pano_cut = s_cut ? 1.0 : 0.0;
        pano_valid = VALID;
    }
}

//!HOOK OUTPUT
//!BIND HOOKED
//!BIND pano_state
//!DESC Panoramic: remap

#define NM 512

float pano_map_at(int i)
{
    return pano_map[clamp(i, 0, NM)];
}

vec4 hook()
{
    vec2 pos = HOOKED_pos;
    float r = (target_size.x / target_size.y) / (input_size.x / input_size.y);
    if (r <= 1.001 || pano_valid != 7531.0)
        return HOOKED_tex(pos);

    // Linear lookup: the table has an entry every few output pixels and the profile is
    // smoothed, so this is within a small fraction of a pixel of a smooth curve
    float f = clamp(pos.x, 0.0, 1.0) * float(NM);
    int i = min(int(floor(f)), NM - 1);
    float p1 = pano_map_at(i);
    float p2 = pano_map_at(i + 1);
    float u = mix(p1, p2, f - float(i));
    vec4 color = HOOKED_tex(vec2(clamp(u, 0.0, 1.0), pos.y));

#if debug_overlay
    // Grid every 5% of the source width: wider gaps = more stretch
    float gu = u * 20.0;
    float gd = abs(fract(gu + 0.5) - 0.5);
    if (gd < fwidth(gu) * 0.75)
        color.rgb = mix(color.rgb, vec3(0.0, 1.0, 1.0), 0.6);

    // Local stretch graph in the top quarter, from 0.8x to 2.6x
    if (pos.y < 0.25) {
        float stretch = r / (float(NM) * max(p2 - p1, 1e-6));
        float gy = 0.25 * (1.0 - (stretch - 0.8) / 1.8);
        float px = HOOKED_pt.y;
        color.rgb *= 0.55;
        if (abs(pos.y - 0.25 * (1.0 - (1.0 - 0.8) / 1.8)) < px)
            color.rgb = vec3(0.6);
        if (abs(pos.y - 0.25 * (1.0 - (r - 0.8) / 1.8)) < px)
            color.rgb = vec3(0.3, 0.6, 1.0);
        if (abs(pos.y - gy) < 2.0 * px)
            color.rgb = pano_cut > 0.5 ? vec3(1.0, 0.2, 0.2) : vec3(1.0, 0.85, 0.1);
    }
#endif
    return color;
}
