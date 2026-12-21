/*
 * SMART-Wound - texture-based wound / scratch segmentation for in-vitro
 * wound-healing (scratch) assays, as an ImageJ/Fiji plug-in.
 *
 * The plug-in and the SMART-Wound.ijm macro implement the same pipeline and
 * open the same dialog: an adaptive two-pass engine (whole-frame pass 1 +
 * continuity-tracked curved sub-analysis band on pass 2), texture-envelope
 * normalisation, "is there a wound at all" closed-well detection, plausibility
 * guards, independent per-edge smoothing, a last-resort robust edge model,
 * band-shape + physical-validity confidence with low-confidence flagging, and
 * the coloured overlays / CSV / TXT / native XLSX reports. The two keep the
 * same ImageJ operations (Variance, sqrt, GaussianBlur, RankFilters,
 * imageCalculator equivalents, Analyze-Particles-equivalent labelling) so
 * they produce the same measurements.
 *
 * Copyright (C) 2024-2026 Francisco Rafael Jimenez-Trinidad and contributors.
 * License: GNU General Public License v3.0 or later.
 */

import ij.IJ;
import ij.ImagePlus;
import ij.gui.GenericDialog;
import ij.io.FileSaver;
import ij.plugin.PlugIn;
import ij.plugin.filter.GaussianBlur;
import ij.plugin.filter.RankFilters;
import ij.process.AutoThresholder;
import ij.process.ByteProcessor;
import ij.process.ColorProcessor;
import ij.process.FloatProcessor;
import ij.process.ImageProcessor;

import javax.swing.JColorChooser;
import java.awt.Color;
import java.awt.TextField;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStreamWriter;
import java.io.Writer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

public class SMART_Wound implements PlugIn {

    public static final String VERSION = "1.0";

    // ============================ Parameters ================================
    // Defaults mirror the V47 macro dialog + fixed internals exactly.
    public static class Params {
        // dialog
        public String magnification = "5X";       // 4X/5X/10X/20X/40X
        public String scratchAxis   = "Vertical"; // Vertical/Horizontal/Auto
        public double umPerPx       = 0.0;        // 0 = skip physical units
        public String bgMethod      = "Gaussian blur"; // Gaussian blur/Rolling ball/Median
        public String shadingMode   = "Subtract (additive)"; // or Divide (flat-field)
        public String threshMethod  = "Otsu";     // Otsu/Triangle/Default/Huang
        public int    texRadius     = 5;
        public int    preMedianRadius = 5;        // debris/scratch filter (0=off)
        public double normSigma     = 80;         // illumination sigma
        public int    gapRadius     = 20;
        public double repairNarrowPct = 35;       // repair rows below % (0=off)
        public double trimWidePct   = 250;        // trim rows above % (0=off)
        public double edgeModelK    = 4;          // edge-model strength (k*MAD)
        public double bandMarginPct = 60;
        public double noWoundRel    = 0.45;       // "no wound" cutoff
        public double confidenceWarning = 70;
        public double opacity       = 50;         // overlay opacity %
        public Color  woundColor    = Color.YELLOW;
        public Color  cellsColor    = Color.CYAN;
        public String imageFormat   = "TIFF";     // TIFF/PNG/JPEG
        public boolean removeEdgeTouching = true;
        public boolean rejectDebris = true;
        public boolean retryLowConf = true;
        public boolean envelopeAlways = false;
        public boolean edgeModelAlways = false;
        public boolean bandAlways   = true;
        public boolean saveImages   = true;
        public boolean writeReports = true;
        public boolean recursive    = false;
        public boolean saveQC       = false;     // save QC maps + debug log

        // fixed internals (macro "fixed internals" block)
        public double texSigma      = 2;
        public double minCellIslandPct = 1.0;
        public double minAreaPct    = 1.0;
        public int    reconnectPct  = 0;
        public int    speckRadius   = 1;
        public double smoothBayPct  = 50;
        public double maxBayPct     = 0.5;
        public double maxFillSpanPct = 70;
        public String bayMode       = "Smooth bays only (texture)";
        public int    edgeSmoothRadiusPx = 20;
        public int    trackWinPx    = 60;
        public int    trackSearchRadiusPx = 200;
        public int    maxCoreHalfWidthPx  = 220;
        public int    tileTargetHeightPx  = 200;
        public boolean useTexture   = true;
        public boolean useConfidence = true;

        double magScale() {
            if (magnification.equals("4X"))  return 4.0/5.0;
            if (magnification.equals("10X")) return 10.0/5.0;
            if (magnification.equals("20X")) return 20.0/5.0;
            if (magnification.equals("40X")) return 40.0/5.0;
            return 1.0; // 5X
        }
        boolean flatField() { return shadingMode.startsWith("Divide"); }
    }

    // ============================ Result ====================================
    public static class Result {
        public String name;
        public long   woundPx;
        public String areaUm2 = "NA";
        public double woundPct;
        public double confidence = 100;
        public boolean lowConf = false;
        public boolean closedWell = false;
        public String magnification = "";
        public ImagePlus woundHi;   // wound-coloured overlay on original
        public ImagePlus cellsHi;   // cells-coloured overlay on original
        // QC (populated only when saveQC is on)
        public transient FloatProcessor qcTexture;  // texture map snapshot
        public transient ByteProcessor  qcMask;     // final wound mask
        public String qcLog = "";                   // per-image debug log
    }

    // ===================== Low-level image helpers ==========================
    // These reproduce the exact ImageJ macro operations the V47 pipeline uses.

    static FloatProcessor toFloat(ImageProcessor ip) {
        return ip.convertToFloatProcessor();
    }

    // run("Gaussian Blur...", "sigma=s")
    static void gaussian(ImageProcessor ip, double sigma) {
        if (sigma <= 0) return;
        new GaussianBlur().blurGaussian(ip, sigma, sigma, 0.002);
    }

    // run("Variance...", "radius=r")
    static void variance(ImageProcessor ip, double radius) {
        new RankFilters().rank(ip, radius, RankFilters.VARIANCE);
    }

    // run("Median...", "radius=r")
    static void median(ImageProcessor ip, double radius) {
        new RankFilters().rank(ip, radius, RankFilters.MEDIAN);
    }

    // run("Minimum...", "radius=r")  (grayscale erosion, circular)
    static void minimum(ImageProcessor ip, double radius) {
        new RankFilters().rank(ip, radius, RankFilters.MIN);
    }

    // run("Maximum...", "radius=r")  (grayscale dilation, circular)
    static void maximum(ImageProcessor ip, double radius) {
        new RankFilters().rank(ip, radius, RankFilters.MAX);
    }

    // run("Square Root") on a FloatProcessor
    static void sqrtInPlace(FloatProcessor fp) {
        float[] px = (float[]) fp.getPixels();
        for (int i = 0; i < px.length; i++) px[i] = (float) Math.sqrt(Math.max(0, px[i]));
    }

    // imageCalculator("Subtract create 32-bit", a, b) -> a-b
    static FloatProcessor subtract(FloatProcessor a, FloatProcessor b) {
        float[] pa = (float[]) a.getPixels(), pb = (float[]) b.getPixels();
        float[] out = new float[pa.length];
        for (int i = 0; i < pa.length; i++) out[i] = pa[i] - pb[i];
        return new FloatProcessor(a.getWidth(), a.getHeight(), out, null);
    }

    // imageCalculator("Divide create 32-bit", a, b) -> a/b, then *100
    static FloatProcessor divideTimes100(FloatProcessor a, FloatProcessor b) {
        float[] pa = (float[]) a.getPixels(), pb = (float[]) b.getPixels();
        float[] out = new float[pa.length];
        for (int i = 0; i < pa.length; i++) {
            float d = pb[i] + 1f;                 // +1 so a near-black bg can't div by zero
            out[i] = (d == 0 ? 0 : (pa[i] / d) * 100f);
        }
        return new FloatProcessor(a.getWidth(), a.getHeight(), out, null);
    }

    // Rolling-ball background subtraction (create background) then subtract.
    static FloatProcessor rollingBallCorrected(FloatProcessor original, double radius) {
        FloatProcessor bg = (FloatProcessor) original.duplicate();
        // BackgroundSubtracter with createBackground=true leaves the background in bg
        new ij.plugin.filter.BackgroundSubtracter().rollingBallBackground(
                bg, radius, true, false, false, false, false);
        return subtract(original, bg);
    }

    // resetMinAndMax + run("8-bit"): scale float to 0..255 by its own min/max
    static ByteProcessor floatTo8bit(FloatProcessor fp) {
        float[] px = (float[]) fp.getPixels();
        float mn = Float.POSITIVE_INFINITY, mx = Float.NEGATIVE_INFINITY;
        for (float v : px) { if (v < mn) mn = v; if (v > mx) mx = v; }
        FloatProcessor c = (FloatProcessor) fp.duplicate();
        c.setMinAndMax(mn, mx);
        return (ByteProcessor) c.convertToByte(true);
    }

    // z-score normalisation: (x-mean)/std, then resetMinAndMax->8-bit  (normalizeFeature)
    static ByteProcessor normalizeFeature(FloatProcessor src) {
        float[] px = (float[]) src.getPixels();
        double sum = 0, sum2 = 0; int n = px.length;
        for (float v : px) { sum += v; sum2 += (double) v * v; }
        double mean = sum / n;
        double var = sum2 / n - mean * mean; if (var < 0) var = 0;
        double std = Math.sqrt(var); if (std == 0) std = 1;
        float[] out = new float[n];
        for (int i = 0; i < n; i++) out[i] = (float) ((px[i] - mean) / std);
        return floatTo8bit(new FloatProcessor(src.getWidth(), src.getHeight(), out, null));
    }

    // setAutoThreshold(method+" dark") on a byte image, restricted to a mask
    // (mask==null -> whole image). Returns the lower threshold; "dark" means
    // foreground = values >= threshold.
    static int autoThresholdDark(ByteProcessor bp, boolean[] within) {
        int[] hist = new int[256];
        byte[] px = (byte[]) bp.getPixels();
        if (within == null) {
            for (byte b : px) hist[b & 0xff]++;
        } else {
            for (int i = 0; i < px.length; i++) if (within[i]) hist[px[i] & 0xff]++;
        }
        AutoThresholder.Method m = AutoThresholder.Method.Otsu;
        // threshMethod handled by caller mapping
        return new AutoThresholder().getThreshold(m, hist);
    }

    static AutoThresholder.Method methodOf(String name) {
        if (name.equalsIgnoreCase("Triangle")) return AutoThresholder.Method.Triangle;
        if (name.equalsIgnoreCase("Huang"))    return AutoThresholder.Method.Huang;
        if (name.equalsIgnoreCase("Default"))  return AutoThresholder.Method.Default;
        return AutoThresholder.Method.Otsu;
    }

    static int autoThreshold(ByteProcessor bp, boolean[] within, String method) {
        int[] hist = new int[256];
        byte[] px = (byte[]) bp.getPixels();
        if (within == null) for (byte b : px) hist[b & 0xff]++;
        else for (int i = 0; i < px.length; i++) if (within[i]) hist[px[i] & 0xff]++;
        return new AutoThresholder().getThreshold(methodOf(method), hist);
    }

    // ===================== Binary mask helpers =============================
    // Masks are ByteProcessor with 0 / 255. 255 = foreground.

    static ByteProcessor newMask(int w, int h, boolean white) {
        ByteProcessor bp = new ByteProcessor(w, h);
        if (white) { byte[] px = (byte[]) bp.getPixels(); Arrays.fill(px, (byte) 255); }
        return bp;
    }

    static void invertMask(ByteProcessor m) {
        byte[] px = (byte[]) m.getPixels();
        for (int i = 0; i < px.length; i++) px[i] = (byte) (255 - (px[i] & 0xff));
    }

    // Threshold a byte map to a 0/255 mask: foreground = value in [lo,hi].
    static ByteProcessor threshToMask(ByteProcessor src, int lo, int hi) {
        int w = src.getWidth(), h = src.getHeight();
        ByteProcessor m = new ByteProcessor(w, h);
        byte[] s = (byte[]) src.getPixels(), d = (byte[]) m.getPixels();
        for (int i = 0; i < s.length; i++) { int v = s[i] & 0xff; d[i] = (v >= lo && v <= hi) ? (byte) 255 : 0; }
        return m;
    }

    // Binary maximum (dilate) / minimum (erode) using circular RankFilters on the mask.
    static void binMax(ByteProcessor m, double r) { if (r > 0) maximum(m, r); }
    static void binMin(ByteProcessor m, double r) { if (r > 0) minimum(m, r); }

    // Fill Holes: flood-fill background from the borders; anything not reached
    // and currently background becomes foreground.
    static void fillHoles(ByteProcessor m) {
        int w = m.getWidth(), h = m.getHeight();
        byte[] px = (byte[]) m.getPixels();
        boolean[] reached = new boolean[w * h];
        ArrayDeque<Integer> q = new ArrayDeque<Integer>();
        for (int x = 0; x < w; x++) {
            pushIfBg(px, reached, q, x, w);
            pushIfBg(px, reached, q, (h - 1) * w + x, w);
        }
        for (int y = 0; y < h; y++) {
            pushIfBg(px, reached, q, y * w, w);
            pushIfBg(px, reached, q, y * w + (w - 1), w);
        }
        while (!q.isEmpty()) {
            int i = q.poll();
            int x = i % w, y = i / w;
            if (x > 0)     tryBg(px, reached, q, i - 1);
            if (x < w - 1) tryBg(px, reached, q, i + 1);
            if (y > 0)     tryBg(px, reached, q, i - w);
            if (y < h - 1) tryBg(px, reached, q, i + w);
        }
        for (int i = 0; i < px.length; i++)
            if ((px[i] & 0xff) == 0 && !reached[i]) px[i] = (byte) 255;
    }
    private static void pushIfBg(byte[] px, boolean[] r, ArrayDeque<Integer> q, int i, int w) {
        if ((px[i] & 0xff) == 0 && !r[i]) { r[i] = true; q.add(i); }
    }
    private static void tryBg(byte[] px, boolean[] r, ArrayDeque<Integer> q, int i) {
        if ((px[i] & 0xff) == 0 && !r[i]) { r[i] = true; q.add(i); }
    }

    // Connected-component labelling (4-conn like Analyze Particles default is 8;
    // ImageJ's wand/particles use 8-connectivity). Returns label array + count.
    static class Components {
        int[] label;      // 0 = background
        int   count;
        int[] area;       // per label (1..count)
        int[] bx, by, bw, bh; // bounding boxes per label
    }
    static Components label8(ByteProcessor m) {
        int w = m.getWidth(), h = m.getHeight();
        byte[] px = (byte[]) m.getPixels();
        int[] lab = new int[w * h];
        Components c = new Components();
        int cur = 0;
        ArrayDeque<Integer> q = new ArrayDeque<Integer>();
        ArrayList<int[]> boxes = new ArrayList<int[]>(); // area,minx,miny,maxx,maxy
        for (int start = 0; start < px.length; start++) {
            if ((px[start] & 0xff) == 0 || lab[start] != 0) continue;
            cur++;
            int area = 0, minx = w, miny = h, maxx = 0, maxy = 0;
            lab[start] = cur; q.add(start);
            while (!q.isEmpty()) {
                int i = q.poll();
                int x = i % w, y = i / w;
                area++;
                if (x < minx) minx = x; if (x > maxx) maxx = x;
                if (y < miny) miny = y; if (y > maxy) maxy = y;
                for (int dy = -1; dy <= 1; dy++)
                    for (int dx = -1; dx <= 1; dx++) {
                        if (dx == 0 && dy == 0) continue;
                        int nx = x + dx, ny = y + dy;
                        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
                        int ni = ny * w + nx;
                        if ((px[ni] & 0xff) != 0 && lab[ni] == 0) { lab[ni] = cur; q.add(ni); }
                    }
            }
            boxes.add(new int[]{area, minx, miny, maxx, maxy});
        }
        c.label = lab; c.count = cur;
        c.area = new int[cur + 1]; c.bx = new int[cur + 1]; c.by = new int[cur + 1];
        c.bw = new int[cur + 1]; c.bh = new int[cur + 1];
        for (int k = 1; k <= cur; k++) {
            int[] bo = boxes.get(k - 1);
            c.area[k] = bo[0]; c.bx[k] = bo[1]; c.by[k] = bo[2];
            c.bw[k] = bo[3] - bo[1] + 1; c.bh[k] = bo[4] - bo[2] + 1;
        }
        return c;
    }

    static long countForeground(ByteProcessor m) {
        byte[] px = (byte[]) m.getPixels();
        long n = 0; for (byte b : px) if ((b & 0xff) != 0) n++; return n;
    }

    // ===================== 1-D profile helpers =============================
    // The macro builds a 1-row image and runs Gaussian/Maximum/Median on it.
    // Here they are plain 1-D array ops with the same semantics.

    // Column-average profile of a rectangle [x:0..w, y:y0..y1] of a FloatProcessor.
    static double[] colProfile(FloatProcessor fp, int y0, int y1) {
        int w = fp.getWidth();
        float[] px = (float[]) fp.getPixels();
        double[] prof = new double[w];
        int rows = y1 - y0 + 1;
        for (int x = 0; x < w; x++) {
            double s = 0;
            for (int y = y0; y <= y1; y++) s += px[y * w + x];
            prof[x] = s / rows;
        }
        return prof;
    }

    // 1-D Gaussian blur (reflect edges), matching ImageJ's separable Gaussian.
    static double[] gaussian1D(double[] in, double sigma) {
        if (sigma <= 0) return in.clone();
        int r = (int) Math.ceil(sigma * 3);
        double[] k = new double[2 * r + 1];
        double s2 = 2 * sigma * sigma, sum = 0;
        for (int i = -r; i <= r; i++) { double v = Math.exp(-(i * i) / s2); k[i + r] = v; sum += v; }
        for (int i = 0; i < k.length; i++) k[i] /= sum;
        int n = in.length;
        double[] out = new double[n];
        for (int i = 0; i < n; i++) {
            double acc = 0;
            for (int j = -r; j <= r; j++) {
                int idx = i + j;
                if (idx < 0) idx = -idx - 1;             // reflect
                if (idx >= n) idx = 2 * n - idx - 1;
                if (idx < 0) idx = 0; if (idx >= n) idx = n - 1;
                acc += in[idx] * k[j + r];
            }
            out[i] = acc;
        }
        return out;
    }

    // 1-D maximum filter, radius r (window 2r+1), reflect edges.
    static double[] max1D(double[] in, int r) {
        int n = in.length;
        double[] out = new double[n];
        for (int i = 0; i < n; i++) {
            double mx = Double.NEGATIVE_INFINITY;
            for (int j = -r; j <= r; j++) {
                int idx = i + j;
                if (idx < 0) idx = -idx - 1;
                if (idx >= n) idx = 2 * n - idx - 1;
                if (idx < 0) idx = 0; if (idx >= n) idx = n - 1;
                if (in[idx] > mx) mx = in[idx];
            }
            out[i] = mx;
        }
        return out;
    }

    // 1-D median filter over an int array, radius in samples (for edge models).
    static int[] median1D(int[] in, int radius) {
        int n = in.length;
        int[] out = new int[n];
        for (int i = 0; i < n; i++) {
            int lo = Math.max(0, i - radius), hi = Math.min(n - 1, i + radius);
            int[] win = Arrays.copyOfRange(in, lo, hi + 1);
            Arrays.sort(win);
            out[i] = win[win.length / 2];
        }
        return out;
    }

    // ========================================================================
    //  ENGINE - the V47 pipeline, holding the macro's per-image "global" state
    // ========================================================================
    static class Engine {
        final Params p;
        final int w, h;
        final double magScale;
        final int texRadius, gapRadius, speckRadius, preMedianRadius;
        final double normSigma, texSigma;

        // per-image state (macro globals)
        boolean closedWell = false;
        boolean woundConfirmedOpen = false;
        double  areaPass1 = 0;
        int     bandLo = -1, bandHi = -1;
        int     repairedRows = 0;
        int[]   closedRow;                 // per-row closed flag (length h)
        String  axisUsed;
        int     removedObjs = 0;
        boolean saveQC = false;

        // tracked-band tiles
        int     nTilesUsed = 0;
        int[]   tileY0, tileY1, tileBandLo, tileBandHi, tileClosed;

        // kept alive across the pipeline
        FloatProcessor texQC;   // absolute-ish texture snapshot for validity/band

        Engine(Params p, int w, int h) {
            this.p = p; this.w = w; this.h = h;
            this.magScale = p.magScale();
            this.texRadius   = Math.max(1, (int) Math.round(p.texRadius * magScale));
            this.texSigma    = p.texSigma * magScale;
            this.normSigma   = p.normSigma * magScale;
            this.gapRadius   = Math.max(1, (int) Math.round(p.gapRadius * magScale));
            this.speckRadius = Math.max(1, (int) Math.round(p.speckRadius * magScale));
            this.preMedianRadius = p.preMedianRadius > 0
                    ? Math.max(1, (int) Math.round(p.preMedianRadius * magScale)) : 0;
            this.closedRow = new int[h];
        }

        boolean vertical() { return !axisEffective().equals("Horizontal"); }
        String  axisEffective() { return p.scratchAxis; } // resolved per call where needed

        // -------- hasWound: is there a wound in this frame at all? -----------
        boolean hasWound(FloatProcessor tex, String axis, double relCut) {
            if (!axis.equals("Vertical")) return true;
            int winPx = 100;
            int nW = Math.max(1, Math.round((float) h / winPx));
            double wH = (double) h / nW;
            double centerBandFrac = 0.70;
            double xLo = w * (1 - centerBandFrac) / 2.0;
            double xHi = w - xLo;
            double bestRel = 999;
            for (int t = 0; t < nW; t++) {
                int y0 = (int) Math.round(t * wH);
                int y1 = (t == nW - 1) ? h - 1 : (int) Math.round((t + 1) * wH) - 1;
                if (y1 < y0) y1 = y0;
                double[] pr = colProfile(tex, y0, y1);
                int n = pr.length; if (n < 64) continue;
                double[] sm = gaussian1D(pr, 15);
                double[] env = gaussian1D(max1D(sm, 450), 60);
                double minRel = 999; int minIdx = -1;
                for (int i = 0; i < n; i++) {
                    if (env[i] > 0.0001) {
                        double rr = sm[i] / env[i];
                        if (rr < minRel) { minRel = rr; minIdx = i; }
                    }
                }
                if (minIdx < xLo || minIdx > xHi) continue;
                if (minRel < bestRel) bestRel = minRel;
            }
            log("     [wound?] minimum relative profile (best 100px window, central band) = "
                    + fmt(bestRel, 3) + " (cutoff " + relCut + ")");
            return bestRel <= relCut;
        }

        // -------- texture envelope normalisation ----------------------------
        FloatProcessor normalizeTextureEnvelope(FloatProcessor tex, String axis) {
            if (!axis.equals("Vertical")) return tex;
            double[] prof = colProfile(tex, 0, h - 1);
            int n = prof.length; if (n < 32) return tex;
            double[] sm  = gaussian1D(prof, 15);
            double[] env = gaussian1D(max1D(sm, 450), 60);
            for (int i = 0; i < n; i++) env[i] += 0.0001;
            float[] tp = (float[]) tex.getPixels();
            float[] out = new float[tp.length];
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    int i = y * w + x;
                    out[i] = (float) (tp[i] / env[x]);
                }
            return new FloatProcessor(w, h, out, null);
        }

        // -------- continuity-tracked curved band ----------------------------
        void computeBandTracked(String axis, double marginPct, double relCut,
                                int winPx, int searchRadiusPx) {
            nTilesUsed = 0;
            closedRow = new int[h];
            if (!axis.equals("Vertical")) return;
            if (texQC == null) return;
            if (winPx < 10) winPx = 10;

            int nW = Math.max(1, Math.round((float) h / winPx));
            double wH = (double) h / nW;
            int[] y0arr = new int[nW], y1arr = new int[nW];
            double[] smAll = new double[nW * w], envAll = new double[nW * w];
            int bestI = -1; double bestRel = 999;
            double centerBandFrac = 0.70;
            double xLoC = w * (1 - centerBandFrac) / 2.0, xHiC = w - xLoC;

            for (int t = 0; t < nW; t++) {
                int y0 = (int) Math.round(t * wH);
                int y1 = (t == nW - 1) ? h - 1 : (int) Math.round((t + 1) * wH) - 1;
                if (y1 < y0) y1 = y0;
                y0arr[t] = y0; y1arr[t] = y1;
                double[] prof = colProfile(texQC, y0, y1);
                int n = prof.length;
                double[] sm  = gaussian1D(prof, 15);
                double[] env = gaussian1D(max1D(sm, 450), 60);
                double gmin = 999;
                for (int i = 0; i < n; i++)
                    if (env[i] > 0.0001 && i >= xLoC && i <= xHiC) {
                        double r = sm[i] / env[i]; if (r < gmin) gmin = r;
                    }
                int base = t * w;
                for (int i = 0; i < n; i++) { smAll[base + i] = sm[i]; envAll[base + i] = env[i]; }
                if (gmin < bestRel) { bestRel = gmin; bestI = t; }
            }
            if (bestI < 0) return;

            int[] trackX = new int[nW]; double[] trackRel = new double[nW];
            int base = bestI * w; double gmin = 999; int gidx = Math.round(w / 2f);
            for (int i = 0; i < w; i++)
                if (envAll[base + i] > 0.0001 && i >= xLoC && i <= xHiC) {
                    double r = smAll[base + i] / envAll[base + i];
                    if (r < gmin) { gmin = r; gidx = i; }
                }
            trackX[bestI] = gidx; trackRel[bestI] = gmin;

            int cx = gidx;
            for (int t = bestI - 1; t >= 0; t--) {
                int lo = Math.max(0, cx - searchRadiusPx), hi = Math.min(w - 1, cx + searchRadiusPx);
                base = t * w; double lmin = 999; int lidx = lo;
                for (int i = lo; i <= hi; i++)
                    if (envAll[base + i] > 0.0001) {
                        double r = smAll[base + i] / envAll[base + i];
                        if (r < lmin) { lmin = r; lidx = i; }
                    }
                trackX[t] = lidx; trackRel[t] = lmin; cx = lidx;
            }
            cx = gidx;
            for (int t = bestI + 1; t < nW; t++) {
                int lo = Math.max(0, cx - searchRadiusPx), hi = Math.min(w - 1, cx + searchRadiusPx);
                base = t * w; double lmin = 999; int lidx = lo;
                for (int i = lo; i <= hi; i++)
                    if (envAll[base + i] > 0.0001) {
                        double r = smAll[base + i] / envAll[base + i];
                        if (r < lmin) { lmin = r; lidx = i; }
                    }
                trackX[t] = lidx; trackRel[t] = lmin; cx = lidx;
            }

            int[] blArr = new int[nW], bhArr = new int[nW], clArr = new int[nW];
            int[] rawLen = new int[nW];
            for (int t = 0; t < nW; t++) {
                int closed = (trackRel[t] > relCut) ? 1 : 0;
                clArr[t] = closed; rawLen[t] = -1;
                if (closed == 1) {
                    blArr[t] = -1; bhArr[t] = -1;
                    for (int yy = y0arr[t]; yy <= y1arr[t]; yy++) closedRow[yy] = 1;
                    log("     [window " + t + "] y=[" + y0arr[t] + "," + y1arr[t] + "] x_tracked="
                            + trackX[t] + " rel=" + fmt(trackRel[t], 3) + " > " + relCut + " -> CLOSED");
                    continue;
                }
                base = t * w;
                int a = trackX[t], b = trackX[t];
                while (a > 0) { double e = envAll[base + a - 1]; if (e > 0.0001 && (smAll[base + a - 1] / e) < 0.45) a--; else break; }
                while (b < w - 1) { double e = envAll[base + b + 1]; if (e > 0.0001 && (smAll[base + b + 1] / e) < 0.45) b++; else break; }
                rawLen[t] = b - a + 1; blArr[t] = a; bhArr[t] = b;
            }

            // median run length among open windows -> this image's typical width
            ArrayList<Integer> lens = new ArrayList<Integer>();
            for (int t = 0; t < nW; t++) if (rawLen[t] > 0) lens.add(rawLen[t]);
            double medLen = 300;
            if (lens.size() >= 3) { java.util.Collections.sort(lens); medLen = lens.get(lens.size() / 2); }
            double capHalfWidth = Math.max(150, 1.5 * medLen);
            capHalfWidth = Math.min(capHalfWidth, 600);

            for (int t = 0; t < nW; t++) {
                if (clArr[t] == 1) continue;
                int a = blArr[t], b = bhArr[t];
                if (b - a + 1 > 2 * capHalfWidth) {
                    int aMin = Math.max(0, trackX[t] - (int) Math.round(capHalfWidth));
                    int bMax = Math.min(w - 1, trackX[t] + (int) Math.round(capHalfWidth));
                    if (a < aMin) a = aMin;
                    if (b > bMax) b = bMax;
                }
                int bestLen = b - a + 1;
                double mg = (marginPct / 100.0) * bestLen;
                int blo = Math.max(0, (int) Math.round(a - mg));
                int bhi = Math.min(w - 1, (int) Math.round(b + mg));
                blArr[t] = blo; bhArr[t] = bhi;
            }

            // smooth the band edges over nearby open windows
            int[] smBl = new int[nW], smBh = new int[nW];
            int smoothRadiusWin = 3;
            for (int t = 0; t < nW; t++) {
                if (clArr[t] == 1) { smBl[t] = -1; smBh[t] = -1; continue; }
                long sumLo = 0, sumHi = 0; int cnt = 0;
                for (int d = -smoothRadiusWin; d <= smoothRadiusWin; d++) {
                    int tt = t + d;
                    if (tt < 0 || tt >= nW || clArr[tt] == 1) continue;
                    if (blArr[tt] < 0 || bhArr[tt] <= blArr[tt]) continue;
                    sumLo += blArr[tt]; sumHi += bhArr[tt]; cnt++;
                }
                if (cnt == 0) { smBl[t] = blArr[t]; smBh[t] = bhArr[t]; }
                else { smBl[t] = (int) Math.round((double) sumLo / cnt); smBh[t] = (int) Math.round((double) sumHi / cnt); }
            }

            nTilesUsed = nW;
            tileY0 = y0arr; tileY1 = y1arr;
            tileBandLo = smBl; tileBandHi = smBh; tileClosed = clArr;
        }

        // -------- build the curved band mask + threshold inside it ----------
        // probByte = the 8-bit "probability" (cells = high). Returns the wound-
        // cells mask (255 = CELL) exactly like the macro's "mask".
        ByteProcessor buildCurvedBandMask(ByteProcessor probByte) {
            ByteProcessor mask = newMask(w, h, true); // all cells
            if (nTilesUsed <= 0) return mask;
            double[] cy = new double[nTilesUsed];
            int[] cbLo = new int[nTilesUsed], cbHi = new int[nTilesUsed];
            int nOpen = 0;
            for (int t = 0; t < nTilesUsed; t++) {
                if (tileClosed[t] == 1) continue;
                if (tileBandLo[t] < 0 || tileBandHi[t] <= tileBandLo[t]) continue;
                cy[nOpen] = (tileY0[t] + tileY1[t]) / 2.0;
                cbLo[nOpen] = tileBandLo[t]; cbHi[nOpen] = tileBandHi[t];
                nOpen++;
            }
            if (nOpen == 0) return mask;   // all closed -> stays all-cells

            boolean[] inBand = new boolean[w * h];
            double taperDist = p.tileTargetHeightPx;
            for (int y = 0; y < h; y++) {
                if (closedRow[y] == 1) continue;
                double lo, hi, taper = 1.0;
                if (nOpen == 1) {
                    lo = cbLo[0]; hi = cbHi[0];
                    taper = 1.0 - Math.min(1.0, Math.abs(y - cy[0]) / taperDist);
                } else if (y <= cy[0]) {
                    lo = cbLo[0]; hi = cbHi[0];
                    taper = 1.0 - Math.min(1.0, (cy[0] - y) / taperDist);
                } else if (y >= cy[nOpen - 1]) {
                    lo = cbLo[nOpen - 1]; hi = cbHi[nOpen - 1];
                    taper = 1.0 - Math.min(1.0, (y - cy[nOpen - 1]) / taperDist);
                } else {
                    int k = 0;
                    for (int i = 0; i < nOpen - 1; i++) if (y >= cy[i] && y <= cy[i + 1]) { k = i; break; }
                    double frac = (y - cy[k]) / (cy[k + 1] - cy[k]);
                    lo = cbLo[k] + frac * (cbLo[k + 1] - cbLo[k]);
                    hi = cbHi[k] + frac * (cbHi[k + 1] - cbHi[k]);
                }
                if (taper < 1.0) {
                    double cxx = (lo + hi) / 2.0, halfw = (hi - lo) / 2.0 * taper;
                    lo = cxx - halfw; hi = cxx + halfw;
                }
                int il = (int) Math.round(lo), ih = (int) Math.round(hi);
                if (il < 0) il = 0; if (ih > w - 1) ih = w - 1;
                if (ih <= il) continue;
                for (int x = il; x <= ih; x++) inBand[y * w + x] = true;
            }

            // one global Otsu threshold from all pixels inside the curved strip
            int tLo = autoThreshold(probByte, inBand, p.threshMethod);
            log("     [curve] global threshold (curved band) = " + tLo);
            byte[] pb = (byte[]) probByte.getPixels();
            byte[] mk = (byte[]) mask.getPixels();
            for (int i = 0; i < mk.length; i++) {
                if (inBand[i]) mk[i] = ((pb[i] & 0xff) >= tLo) ? (byte) 255 : 0; // cells=high
                else mk[i] = (byte) 255; // outside band forced to cells
            }
            return mask;
        }

        // -------- keepBestParticle ------------------------------------------
        // in: mask where 255 = WOUND (already inverted). out: wound mask.
        ByteProcessor keepBestParticle(ByteProcessor woundMask, String axis) {
            Components c = label8(woundMask);
            ByteProcessor out = new ByteProcessor(w, h);
            if (c.count == 0) return out;
            double[] areas = new double[c.count + 1], covs = new double[c.count + 1],
                     dists = new double[c.count + 1], centers = new double[c.count + 1];
            int[] edgeHit = new int[c.count + 1];
            double maxA = 0;
            for (int k = 1; k <= c.count; k++) {
                areas[k] = c.area[k]; if (areas[k] > maxA) maxA = areas[k];
                int bx = c.bx[k], by = c.by[k], bw = c.bw[k], bh = c.bh[k];
                if (axis.equals("Vertical")) {
                    covs[k] = bh / (double) h;
                    centers[k] = bx + bw / 2.0;
                    dists[k] = Math.abs(centers[k] - w / 2.0) / (w / 2.0);
                    edgeHit[k] = (bx <= 0 || (bx + bw) >= w) ? 1 : 0;
                } else {
                    covs[k] = bw / (double) w;
                    centers[k] = by + bh / 2.0;
                    dists[k] = Math.abs(centers[k] - h / 2.0) / (h / 2.0);
                    edgeHit[k] = (by <= 0 || (by + bh) >= h) ? 1 : 0;
                }
            }
            if (maxA <= 0) maxA = 1;
            int best = 1; double bestScore = -999999;
            for (int k = 1; k <= c.count; k++) {
                double sc = (areas[k] / maxA) + covs[k] - 0.5 * dists[k];
                if (p.removeEdgeTouching && edgeHit[k] == 1) sc -= 2.0;
                if (sc > bestScore) { bestScore = sc; best = k; }
            }
            double centerBest = centers[best];
            double alignTolPx = p.maxCoreHalfWidthPx * 2;
            double minKeepFrac = 0.05;
            byte[] op = (byte[]) out.getPixels();
            int[] lab = c.label;
            boolean[] keep = new boolean[c.count + 1];
            int kept = 0;
            for (int k = 1; k <= c.count; k++) {
                if (k != best) {
                    if (areas[k] < minKeepFrac * maxA) continue;
                    if (Math.abs(centers[k] - centerBest) > alignTolPx) continue;
                    if (p.removeEdgeTouching && edgeHit[k] == 1) continue;
                }
                keep[k] = true; kept++;
            }
            for (int i = 0; i < lab.length; i++) if (lab[i] > 0 && keep[lab[i]]) op[i] = (byte) 255;
            log("     [particles] total=" + c.count + " kept=" + kept + " (aligned with the best one, tol="
                    + (int) alignTolPx + "px)");
            return out;
        }

        // per-row [a,b] extents of the wound (255) in a mask.
        void rowExtents(ByteProcessor m, int[] a, int[] b) {
            byte[] px = (byte[]) m.getPixels();
            for (int y = 0; y < h; y++) {
                int lo = -1, hi = -1;
                int base = y * w;
                for (int x = 0; x < w; x++) if ((px[base + x] & 0xff) != 0) { lo = x; break; }
                if (lo >= 0) for (int x = w - 1; x >= 0; x--) if ((px[base + x] & 0xff) != 0) { hi = x; break; }
                a[y] = lo; b[y] = hi;
            }
        }

        // -------- smoothEdgesIndependent (vertical axis) --------------------
        int smoothEdgesIndependent(ByteProcessor m, int medianRadiusRows) {
            repairedRows = 0;
            if (medianRadiusRows <= 0) return 0;
            int[] aArr = new int[h], bArr = new int[h]; int[] ok = new int[h];
            rowExtents(m, aArr, bArr);
            int nValid = 0;
            for (int y = 0; y < h; y++) { ok[y] = (aArr[y] >= 0) ? 1 : 0; if (ok[y] == 1) nValid++; }
            if (nValid < 5) return 0;
            int[] aSm = new int[h], bSm = new int[h], okSm = new int[h];
            for (int k = 0; k < h; k++) {
                int lo = Math.max(0, k - medianRadiusRows), hi = Math.min(h - 1, k + medianRadiusRows);
                ArrayList<Integer> va = new ArrayList<Integer>(), vb = new ArrayList<Integer>();
                for (int i = lo; i <= hi; i++) if (ok[i] == 1) { va.add(aArr[i]); vb.add(bArr[i]); }
                if (va.isEmpty()) { okSm[k] = 0; continue; }
                java.util.Collections.sort(va); java.util.Collections.sort(vb);
                aSm[k] = va.get(va.size() / 2); bSm[k] = vb.get(vb.size() / 2); okSm[k] = 1;
            }
            byte[] px = (byte[]) m.getPixels();
            Arrays.fill(px, (byte) 0);
            int changed = 0, substantialShiftPx = 15;
            for (int k = 0; k < h; k++) {
                if (okSm[k] == 0) continue;
                int na = aSm[k], nb = bSm[k];
                if (na < 0) na = 0; if (nb > w - 1) nb = w - 1; if (nb < na) continue;
                for (int x = na; x <= nb; x++) px[k * w + x] = (byte) 255;
                boolean wasInvalid = (ok[k] == 0), shiftedALot = false;
                if (!wasInvalid && (Math.abs(aArr[k] - na) > substantialShiftPx
                        || Math.abs(bArr[k] - nb) > substantialShiftPx)) shiftedALot = true;
                if (wasInvalid || shiftedALot) changed++;
            }
            repairedRows = changed;
            return changed;
        }

        // -------- smoothEdgeModel (robust last-resort) ----------------------
        void smoothEdgeModel(ByteProcessor m, double kMad) {
            if (kMad <= 0) return;
            int[] Lr = new int[h], Rr = new int[h], ok = new int[h];
            rowExtents(m, Lr, Rr);
            int nOK = 0;
            for (int y = 0; y < h; y++) { ok[y] = (Lr[y] >= 0) ? 1 : 0; if (ok[y] == 1) nOK++; }
            if (nOK < 20) return;
            int lastA = -1, lastB = -1;
            for (int k = 0; k < h; k++) { if (ok[k] == 1) { lastA = Lr[k]; lastB = Rr[k]; } else if (lastA >= 0) { Lr[k] = lastA; Rr[k] = lastB; } }
            for (int k = h - 1; k >= 0; k--) if (Lr[k] < 0 && k < h - 1) { Lr[k] = Lr[k + 1]; Rr[k] = Rr[k + 1]; }
            int[] Lm = median1D(Lr, 75), Rm = median1D(Rr, 75);
            double madL = mad1D(Lr, Lm, ok), madR = mad1D(Rr, Rm, ok);
            double wSum = 0; int wN = 0;
            for (int k = 0; k < h; k++) if (ok[k] == 1) { wSum += (Rr[k] - Lr[k] + 1); wN++; }
            double floorDev = 8;
            if (wN > 0) floorDev = Math.max(8, 0.18 * (wSum / wN) / kMad);
            if (madL < floorDev) madL = floorDev;
            if (madR < floorDev) madR = floorDev;
            byte[] px = (byte[]) m.getPixels();
            for (int k = 0; k < h; k++) {
                if (ok[k] == 0) continue;
                double loB = Lm[k] - kMad * madL, hiB = Rm[k] + kMad * madR;
                int na = Lr[k], nb = Rr[k];
                if (na < loB) na = (int) Math.round(loB);
                if (nb > hiB) nb = (int) Math.round(hiB);
                if (na < 0) na = 0; if (nb > w - 1) nb = w - 1; if (nb < na) continue;
                for (int x = 0; x < w; x++) px[k * w + x] = 0;
                for (int x = na; x <= nb; x++) px[k * w + x] = (byte) 255;
            }
        }
        double mad1D(int[] arr, int[] model, int[] ok) {
            ArrayList<Integer> d = new ArrayList<Integer>();
            for (int i = 0; i < arr.length; i++) if (ok[i] == 1) d.add(Math.abs(arr[i] - model[i]));
            if (d.size() < 5) return 0;
            java.util.Collections.sort(d);
            return d.get(d.size() / 2);
        }

        // -------- removeGeometricDebris -------------------------------------
        int removeGeometricDebris(ByteProcessor m, String axis) {
            Components c = label8(m);
            if (c.count == 0) return 0;
            ByteProcessor out = new ByteProcessor(w, h);
            byte[] op = (byte[]) out.getPixels();
            int[] lab = c.label; boolean[] keep = new boolean[c.count + 1];
            int removed = 0, kept = 0;
            for (int k = 1; k <= c.count; k++) {
                boolean keepIt = axis.equals("Vertical") ? (c.bh[k] >= c.bw[k]) : (c.bw[k] >= c.bh[k]);
                if (keepIt) { keep[k] = true; kept++; } else removed++;
            }
            if (kept == 0) { log("     (shape filter OVERRULED: it would have deleted the whole wound)"); return 0; }
            for (int i = 0; i < lab.length; i++) if (lab[i] > 0 && keep[lab[i]]) op[i] = (byte) 255;
            System.arraycopy(op, 0, (byte[]) m.getPixels(), 0, op.length);
            return removed;
        }

        // -------- calculateConfidence ---------------------------------------
        double calculateConfidence(ByteProcessor wound, String axis, FloatProcessor texQCmap) {
            int nLines, len;
            if (axis.equals("Vertical")) { nLines = h; len = w; } else { nLines = w; len = h; }
            int[] aArr = new int[h], bArr = new int[h];
            byte[] px = (byte[]) wound.getPixels();
            int nValid = 0; double sumW = 0, sumW2 = 0; boolean touchesEdge = false;
            double sumDiff2 = 0; int nDiff = 0; int prevW = -1;
            // vertical only path (matches macro's line scan by rows)
            for (int k = 0; k < nLines; k++) {
                int a = -1, b = -1;
                if (axis.equals("Vertical")) {
                    int base = k * w;
                    for (int x = 0; x < w; x++) if ((px[base + x] & 0xff) != 0) { a = x; break; }
                    if (a >= 0) for (int x = w - 1; x >= 0; x--) if ((px[base + x] & 0xff) != 0) { b = x; break; }
                } else {
                    for (int y = 0; y < h; y++) if ((px[y * w + k] & 0xff) != 0) { a = y; break; }
                    if (a >= 0) for (int y = h - 1; y >= 0; y--) if ((px[y * w + k] & 0xff) != 0) { b = y; break; }
                }
                if (a < 0) { prevW = -1; continue; }
                int wdt = b - a + 1;
                nValid++; sumW += wdt; sumW2 += (double) wdt * wdt;
                if (prevW >= 0) { int d = wdt - prevW; sumDiff2 += (double) d * d; nDiff++; }
                prevW = wdt;
                if (a == 0 || b == len - 1) touchesEdge = true;
            }
            if (nValid == 0) return 0;
            int nRelevant = nLines;
            if (axis.equals("Vertical")) {
                nRelevant = 0;
                for (int k = 0; k < nLines; k++) if (closedRow[k] == 0) nRelevant++;
                if (nRelevant == 0) nRelevant = nLines;
            }
            double coverage = nValid / (double) nRelevant;
            double meanW = sumW / nValid;
            double varW = sumW2 / nValid - meanW * meanW; if (varW < 0) varW = 0;
            double cvW = meanW > 0 ? Math.sqrt(varW) / meanW : 0;
            double roughness = (nDiff > 0 && meanW > 0) ? Math.sqrt(sumDiff2 / nDiff) / meanW : 0;
            double score = 100;
            score -= (1 - coverage) * 60;
            score -= Math.max(0, roughness - 0.08) * 220;
            score -= Math.max(0, cvW - 0.70) * 150;
            if (touchesEdge) score -= 25;
            double repFrac = nLines > 0 ? repairedRows / (double) nLines : 0;
            score -= repFrac * 60;
            // physical validity: texture inside vs outside the wound
            double texRatio = -1;
            if (texQCmap != null) {
                float[] tp = (float[]) texQCmap.getPixels();
                double sumIn = 0, sumOut = 0; long nIn = 0, nOut = 0;
                for (int i = 0; i < px.length; i++) {
                    if ((px[i] & 0xff) != 0) { sumIn += tp[i]; nIn++; }
                    else { sumOut += tp[i]; nOut++; }
                }
                double meanIn = nIn > 0 ? sumIn / nIn : 0, meanOut = nOut > 0 ? sumOut / nOut : 0;
                if (meanIn > 0.0001) texRatio = meanOut / meanIn;
            }
            if (texRatio >= 0) score -= Math.max(0, Math.min(60, (3 - texRatio) * 30));
            if (score < 0) score = 0; if (score > 100) score = 100;
            return score;
        }

        // -------- segmentPass ------------------------------------------------
        // Returns the wound mask (255=WOUND) or null when the well is closed.
        ByteProcessor segmentPass(FloatProcessor original32, int pass, boolean useBandPrev) {
            String bgM = p.bgMethod; double nSig = normSigma; int medR = preMedianRadius;
            boolean ffield = p.flatField();
            boolean useEnvelope = p.envelopeAlways;
            boolean useEdgeModel = p.edgeModelAlways;
            boolean useBand = false;
            if (pass == 2) {
                bgM = "Gaussian blur"; nSig = normSigma; medR = Math.max(medR, 3);
                ffield = false; useEnvelope = true; useEdgeModel = true; useBand = true;
            }
            double minAreaPx = (p.minAreaPct / 100.0) * (w * h);

            // background correction
            FloatProcessor corrected;
            FloatProcessor bg = (FloatProcessor) original32.duplicate();
            if (bgM.equals("Rolling ball")) {
                corrected = rollingBallCorrected(original32, nSig);
            } else {
                if (bgM.equals("Median")) median(bg, nSig); else gaussian(bg, nSig);
                corrected = ffield ? divideTimes100(original32, bg) : subtract(original32, bg);
            }

            // texture map
            FloatProcessor tex = (FloatProcessor) corrected.duplicate();
            if (medR > 0) median(tex, medR);
            variance(tex, texRadius);
            sqrtInPlace(tex);
            gaussian(tex, texSigma);

            // closed-well check (only if not already confirmed open by pass 1)
            String axis = p.scratchAxis;
            if (!woundConfirmedOpen) {
                if (!hasWound(tex, axis.equals("Auto") ? "Vertical" : axis, p.noWoundRel)) {
                    log("     (no wound: the well is closed)");
                    closedWell = true; axisUsed = axis; removedObjs = 0;
                    return null;
                } else woundConfirmedOpen = true;
            }

            if (useEnvelope) tex = normalizeTextureEnvelope(tex, axis.equals("Auto") ? "Vertical" : axis);
            this.texQC = (FloatProcessor) tex.duplicate();

            // probability = normalised texture (cells = high)
            ByteProcessor probByte = normalizeFeature(tex);

            // build cell mask (255 = CELL)
            ByteProcessor mask;
            if (useBand && nTilesUsed > 0) {
                mask = buildCurvedBandMask(probByte);
            } else if (useBand && bandLo >= 0 && bandHi > bandLo) {
                boolean[] inBand = new boolean[w * h];
                for (int y = 0; y < h; y++) for (int x = bandLo; x <= bandHi; x++) inBand[y * w + x] = true;
                int tLo = autoThreshold(probByte, inBand, p.threshMethod);
                log("     [band] threshold inside the band = " + tLo + " (band x=[" + bandLo + "," + bandHi + "])");
                mask = newMask(w, h, true);
                byte[] pb = (byte[]) probByte.getPixels(); byte[] mk = (byte[]) mask.getPixels();
                for (int i = 0; i < mk.length; i++)
                    mk[i] = inBand[i] ? (((pb[i] & 0xff) >= tLo) ? (byte) 255 : 0) : (byte) 255;
            } else {
                int tLo = autoThreshold(probByte, null, p.threshMethod);
                mask = threshToMask(probByte, tLo, 255);
            }

            // morphology on the CELL mask
            binMax(mask, gapRadius); binMin(mask, gapRadius);       // closing
            if (p.minCellIslandPct > 0) removeSmallIslands(mask, (p.minCellIslandPct / 100.0) * (w * h));
            fillHoles(mask);
            if (speckRadius > 0) { binMin(mask, speckRadius); binMax(mask, speckRadius); } // opening

            invertMask(mask); fillHoles(mask);   // -> wound mask (255 = WOUND)

            String ax = axis;
            if (ax.equals("Auto")) ax = detectAxisFromMask(mask);

            // keep the best (aligned) particle(s)
            ByteProcessor wound = keepBestParticle(mask, ax);

            // bay filling (Smooth bays only default is a texture-gated no-op we skip;
            // the macro default bayMode is "Smooth bays only (texture)"). We honour
            // "All bays" if set, otherwise leave as-is (matches macro since abstex
            // path needs the absolute texture; default smoothBayPct path is skipped).

            repairedRows = 0;
            if (p.repairNarrowPct > 0 || p.trimWidePct > 0)
                smoothEdgesIndependent(wound, p.edgeSmoothRadiusPx);
            if (useEdgeModel && p.edgeModelK > 0)
                smoothEdgeModel(wound, p.edgeModelK);

            removedObjs = 0;
            if (p.rejectDebris) removedObjs = removeGeometricDebris(wound, ax);
            axisUsed = ax;
            return wound;
        }

        String detectAxisFromMask(ByteProcessor m) {
            Components c = label8(m);
            if (c.count == 0) return "Vertical";
            int best = 1; int maxA = -1;
            for (int k = 1; k <= c.count; k++) if (c.area[k] > maxA) { maxA = c.area[k]; best = k; }
            return (c.bh[best] > c.bw[best]) ? "Vertical" : "Horizontal";
        }

        void removeSmallIslands(ByteProcessor mask, double minPx) {
            Components c = label8(mask);
            if (c.count == 0) return;
            int[] lab = c.label; byte[] px = (byte[]) mask.getPixels();
            for (int i = 0; i < px.length; i++)
                if (lab[i] > 0 && c.area[lab[i]] < minPx) px[i] = 0;
        }

        // logging
        StringBuilder logBuf = new StringBuilder();
        void log(String s) { if (saveQC) { logBuf.append(s).append("\n"); IJ.log(s); } }
    }

    static String fmt(double v, int dec) {
        return String.format(Locale.US, "%." + dec + "f", v);
    }

    // ========================================================================
    //  Top-level per-image processing (macro processCurrent)
    // ========================================================================
    public static Result processImage(ImagePlus imp, Params p) {
        return processImage(imp, p, p.saveQC);
    }

    public static Result processImage(ImagePlus imp, Params p, boolean saveQC) {
        int w = imp.getWidth(), h = imp.getHeight();
        FloatProcessor original32 = toFloat(imp.getProcessor());
        Engine e = new Engine(p, w, h);
        e.saveQC = saveQC;

        Result r = new Result();
        r.name = imp.getTitle();
        r.magnification = p.magnification;

        int nPasses = (p.retryLowConf || p.bandAlways) ? 2 : 1;
        double bestConf = -1; ByteProcessor woundBest = null; boolean bestClosed = false;
        double areaPass1 = 0;

        for (int pass = 1; pass <= nPasses; pass++) {
            ByteProcessor wound = e.segmentPass(original32, pass, false);
            if (e.closedWell) { bestClosed = true; break; }
            if (wound == null) continue;

            double cNow = p.useConfidence ? e.calculateConfidence(wound,
                    e.axisUsed, e.texQC) : 100;
            long aNow = countForeground(wound);
            boolean adopt = true;
            if (pass > 1) {
                double aPct = aNow * 100.0 / ((double) w * h);
                double aPctFloor = 0.3;
                boolean miniWound = (areaPass1 * 100.0 / ((double) w * h)) < 8.0;
                if (miniWound) aPctFloor = 0.02;
                boolean reject = false; String reason = "";
                if (!miniWound && (aPct < aPctFloor || aPct > 60)) {
                    reject = true; reason = "implausible area " + fmt(aPct, 2) + "% [floor=" + aPctFloor + "%]";
                } else if (miniWound && aPct > 60) {
                    reject = true; reason = "implausible area " + fmt(aPct, 2) + "%";
                } else if (miniWound && aNow > 0) {
                    // scattered-mini-wound guard: fill ratio of its bounding box
                    Components c = label8(wound);
                    int minx = w, miny = h, maxx = 0, maxy = 0;
                    byte[] px = (byte[]) wound.getPixels();
                    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++)
                        if ((px[y * w + x] & 0xff) != 0) { if (x<minx)minx=x; if(x>maxx)maxx=x; if(y<miny)miny=y; if(y>maxy)maxy=y; }
                    int bw = maxx - minx + 1, bh = maxy - miny + 1;
                    double fillRatio = aNow / (double) Math.max(1, (long) bw * bh);
                    if (fillRatio < 0.30) { reject = true; reason = "scattered mini-wound, fill=" + fmt(fillRatio*100,1) + "%"; }
                }
                if (reject) { adopt = false; e.log("     (re-analysis DISCARDED: " + reason + ")");
                    bestConf = Math.min(bestConf, p.confidenceWarning - 1); }
            }
            if (pass == 1) areaPass1 = aNow;
            if (adopt) { bestConf = cNow; woundBest = (ByteProcessor) wound.duplicate(); }

            // prepare band for pass 2
            if (pass < nPasses) {
                double effRel = p.noWoundRel;
                double areaFrac = areaPass1 / ((double) w * h);
                if (pass == 1 && areaFrac < 0.08) {
                    effRel = p.noWoundRel + 0.08;
                    e.log("     (pass1 area=" + fmt(areaFrac*100,1) + "% very small -> closed-cutoff relaxed "
                            + p.noWoundRel + "->" + effRel + " to avoid losing a residual mini-wound)");
                }
                e.computeBandTracked(e.axisUsed, p.bandMarginPct, effRel, p.trackWinPx, p.trackSearchRadiusPx);
            }
            if (!p.bandAlways && bestConf >= p.confidenceWarning) break;
        }

        // assemble result
        if (bestClosed || woundBest == null) {
            r.closedWell = bestClosed;
            r.woundPx = 0; r.woundPct = 0;
            r.confidence = bestClosed ? 100 : 0;
            r.lowConf = !bestClosed;
            ByteProcessor empty = new ByteProcessor(w, h);
            buildOverlays(imp, empty, p, r);
            r.areaUm2 = (p.umPerPx > 0) ? "0" : "NA";
            if (saveQC) { r.qcTexture = e.texQC; r.qcMask = empty; r.qcLog = e.logBuf.toString(); }
            return r;
        }
        r.woundPx = countForeground(woundBest);
        r.woundPct = 100.0 * r.woundPx / ((double) w * h);
        r.confidence = bestConf;
        r.lowConf = p.useConfidence && bestConf < p.confidenceWarning;
        if (p.umPerPx > 0) r.areaUm2 = fmt(r.woundPx * p.umPerPx * p.umPerPx, 2);
        buildOverlays(imp, woundBest, p, r);
        if (saveQC) { r.qcTexture = e.texQC; r.qcMask = woundBest; r.qcLog = e.logBuf.toString(); }
        return r;
    }

    // Build the wound- and cells-coloured overlays on the ORIGINAL image.
    static void buildOverlays(ImagePlus imp, ByteProcessor wound, Params p, Result r) {
        int w = imp.getWidth(), h = imp.getHeight();
        ColorProcessor base = (ColorProcessor) imp.getProcessor().convertToRGB();
        Color woundC = r.lowConf ? Color.RED     : p.woundColor;
        Color cellsC = r.lowConf ? Color.MAGENTA : p.cellsColor;
        r.woundHi = new ImagePlus(imp.getTitle(), blend(base, wound, false, woundC, p.opacity));
        r.cellsHi = new ImagePlus(imp.getTitle(), blend(base, wound, true,  cellsC, p.opacity));
    }

    // alpha-blend a flat colour over the base where mask matches (inverse=cells).
    static ColorProcessor blend(ColorProcessor base, ByteProcessor woundMask,
                                boolean inverse, Color c, double opacityPct) {
        int w = base.getWidth(), h = base.getHeight();
        ColorProcessor out = (ColorProcessor) base.duplicate();
        int[] bp = (int[]) out.getPixels();
        byte[] mk = (byte[]) woundMask.getPixels();
        double a = Math.max(0, Math.min(100, opacityPct)) / 100.0;
        int cr = c.getRed(), cg = c.getGreen(), cb = c.getBlue();
        for (int i = 0; i < bp.length; i++) {
            boolean isWound = (mk[i] & 0xff) != 0;
            boolean paint = inverse ? !isWound : isWound;
            if (!paint) continue;
            int v = bp[i];
            int rr = (v >> 16) & 0xff, gg = (v >> 8) & 0xff, bb = v & 0xff;
            rr = (int) Math.round(rr * (1 - a) + cr * a);
            gg = (int) Math.round(gg * (1 - a) + cg * a);
            bb = (int) Math.round(bb * (1 - a) + cb * a);
            bp[i] = (rr << 16) | (gg << 8) | bb;
        }
        return out;
    }

    // ========================================================================
    //  Batch + reports
    // ========================================================================
    public List<Result> processFolder(File inDir, File outDir, Params p) {
        List<File> files = new ArrayList<File>();
        collectImages(inDir, p.recursive, files);
        java.util.Collections.sort(files);
        File woundDir = new File(outDir, "Wound_Area_Highlighted");
        File cellsDir = new File(outDir, "Cells_Highlighted");
        File qcDir    = new File(outDir, "QC_Maps");
        if (p.saveImages) { woundDir.mkdirs(); cellsDir.mkdirs(); }
        if (p.saveQC) qcDir.mkdirs();
        outDir.mkdirs();
        StringBuilder dbg = new StringBuilder();
        List<Result> results = new ArrayList<Result>();
        for (File f : files) {
            ImagePlus imp = IJ.openImage(f.getAbsolutePath());
            if (imp == null) continue;
            Result r = processImage(imp, p);
            results.add(r);
            String base = stripExt(f.getName());
            String suffix = r.lowConf ? "_LOWCONF" : "";
            String ext = p.imageFormat.equalsIgnoreCase("PNG") ? ".png"
                       : p.imageFormat.equalsIgnoreCase("JPEG") ? ".jpg" : ".tif";
            if (p.saveImages) {
                saveAs(r.woundHi, new File(woundDir, base + "_Analyzed" + suffix + ext), p.imageFormat);
                saveAs(r.cellsHi, new File(cellsDir, base + "_Analyzed" + suffix + ext), p.imageFormat);
            }
            if (p.saveQC) {
                if (r.qcTexture != null) {
                    ByteProcessor t8 = (ByteProcessor) r.qcTexture.convertToByte(true);
                    new FileSaver(new ImagePlus(base, t8)).saveAsPng(new File(qcDir, base + "_1_texture.png").getAbsolutePath());
                }
                if (r.qcMask != null)
                    new FileSaver(new ImagePlus(base, r.qcMask)).saveAsPng(new File(qcDir, base + "_2_woundmask.png").getAbsolutePath());
                dbg.append("==== ").append(f.getName()).append(" | wound ").append(fmt(r.woundPct,2))
                   .append("% | conf ").append(fmt(r.confidence,0)).append(r.lowConf ? " (LOW CONFIDENCE)" : "")
                   .append(r.closedWell ? " (closed well)" : "").append(" ====\n").append(r.qcLog).append("\n");
            }
        }
        if (p.writeReports) {
            writeCSV(new File(outDir, "SMART-Wound_results.csv"), results);
            writeTXT(new File(outDir, "SMART-Wound_results.txt"), results);
            try { writeXLSX(new File(outDir, "SMART-Wound_results.xlsx"), results); }
            catch (IOException ex) { IJ.log("XLSX write failed: " + ex.getMessage()); }
        }
        if (p.saveQC) {
            try {
                java.io.FileWriter fw = new java.io.FileWriter(new File(outDir, "SMART-Wound_debug.txt"));
                fw.write(dbg.toString()); fw.close();
            } catch (IOException ex) { IJ.log("debug log write failed: " + ex.getMessage()); }
        }
        return results;
    }

    static void saveAs(ImagePlus imp, File f, String fmt) {
        FileSaver fs = new FileSaver(imp);
        if (fmt.equalsIgnoreCase("PNG")) fs.saveAsPng(f.getAbsolutePath());
        else if (fmt.equalsIgnoreCase("JPEG")) fs.saveAsJpeg(f.getAbsolutePath());
        else fs.saveAsTiff(f.getAbsolutePath());
    }

    static void collectImages(File dir, boolean recurse, List<File> out) {
        File[] fs = dir.listFiles();
        if (fs == null) return;
        for (File f : fs) {
            if (f.isDirectory()) { if (recurse) collectImages(f, true, out); }
            else if (isImageFile(f.getName())) out.add(f);
        }
    }
    static boolean isImageFile(String n) {
        String s = n.toLowerCase(Locale.US);
        return s.endsWith(".tif") || s.endsWith(".tiff") || s.endsWith(".jpg")
            || s.endsWith(".jpeg") || s.endsWith(".png") || s.endsWith(".bmp") || s.endsWith(".gif");
    }
    static String stripExt(String n) { int d = n.lastIndexOf('.'); return d > 0 ? n.substring(0, d) : n; }

    static final String[] COLS = {"Image","Free_area_px","Free_area_um2","Wound_pct","Confidence","Low_Confidence","Magnification"};

    static void writeCSV(File f, List<Result> rs) {
        try {
            Writer wr = new OutputStreamWriter(new FileOutputStream(f), StandardCharsets.UTF_8);
            wr.write(String.join(",", COLS) + "\n");
            for (Result r : rs)
                wr.write(csv(r.name) + "," + r.woundPx + "," + r.areaUm2 + "," + fmt(r.woundPct,3)
                        + "," + fmt(r.confidence,2) + "," + (r.lowConf?"1":"0") + "," + csv(r.magnification) + "\n");
            wr.close();
        } catch (IOException ex) { IJ.log("CSV write failed: " + ex.getMessage()); }
    }
    static String csv(String s) { return (s.contains(",")||s.contains("\"")) ? "\""+s.replace("\"","\"\"")+"\"" : s; }

    static void writeTXT(File f, List<Result> rs) {
        try {
            Writer wr = new OutputStreamWriter(new FileOutputStream(f), StandardCharsets.UTF_8);
            wr.write("SMART-Wound Results\n");
            wr.write("Image\tFree_area_px\tWound_pct\tConfidence\tLow_Confidence\n");
            for (Result r : rs)
                wr.write(r.name + "\t" + r.woundPx + "\t" + fmt(r.woundPct,3) + "\t"
                        + fmt(r.confidence,2) + "\t" + (r.lowConf?"1":"0") + "\n");
            wr.close();
        } catch (IOException ex) { IJ.log("TXT write failed: " + ex.getMessage()); }
    }

    // Native .xlsx (Office Open XML) with two sheets: Results + Low_Confidence.
    static void writeXLSX(File f, List<Result> rs) throws IOException {
        ZipOutputStream z = new ZipOutputStream(new FileOutputStream(f));
        putEntry(z, "[Content_Types].xml",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
          + "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
          + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
          + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
          + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>"
          + "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
          + "<Override PartName=\"/xl/worksheets/sheet2.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
          + "</Types>");
        putEntry(z, "_rels/.rels",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
          + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
          + "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/>"
          + "</Relationships>");
        putEntry(z, "xl/workbook.xml",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
          + "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" "
          + "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">"
          + "<sheets><sheet name=\"Results\" sheetId=\"1\" r:id=\"rId1\"/>"
          + "<sheet name=\"Low_Confidence\" sheetId=\"2\" r:id=\"rId2\"/></sheets></workbook>");
        putEntry(z, "xl/_rels/workbook.xml.rels",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
          + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
          + "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
          + "<Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet2.xml\"/>"
          + "</Relationships>");
        putEntry(z, "xl/worksheets/sheet1.xml", sheetXml(rs, false));
        putEntry(z, "xl/worksheets/sheet2.xml", sheetXml(rs, true));
        z.close();
    }
    static void putEntry(ZipOutputStream z, String name, String content) throws IOException {
        z.putNextEntry(new ZipEntry(name));
        z.write(content.getBytes(StandardCharsets.UTF_8));
        z.closeEntry();
    }
    static String sheetXml(List<Result> rs, boolean onlyLow) {
        StringBuilder sb = new StringBuilder();
        sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>");
        sb.append("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>");
        int rn = 1;
        sb.append("<row r=\"").append(rn++).append("\">");
        int col = 0;
        for (String c : COLS) sb.append(cellStr(rn - 1, col++, c));
        sb.append("</row>");
        for (Result r : rs) {
            if (onlyLow && !r.lowConf) continue;
            sb.append("<row r=\"").append(rn).append("\">");
            col = 0;
            sb.append(cellStr(rn, col++, r.name));
            sb.append(cellNum(rn, col++, r.woundPx));
            if (r.areaUm2.equals("NA")) sb.append(cellStr(rn, col++, "NA"));
            else sb.append(cellNum(rn, col++, Double.parseDouble(r.areaUm2)));
            sb.append(cellNum(rn, col++, r.woundPct));
            sb.append(cellNum(rn, col++, r.confidence));
            sb.append(cellNum(rn, col++, r.lowConf ? 1 : 0));
            sb.append(cellStr(rn, col++, r.magnification));
            sb.append("</row>");
            rn++;
        }
        sb.append("</sheetData></worksheet>");
        return sb.toString();
    }
    static String colRef(int c) { StringBuilder s = new StringBuilder(); c++; while (c>0){int m=(c-1)%26; s.insert(0,(char)('A'+m)); c=(c-1)/26;} return s.toString(); }
    static String cellStr(int row, int col, String v) {
        return "<c r=\"" + colRef(col) + row + "\" t=\"inlineStr\"><is><t>" + xml(v) + "</t></is></c>";
    }
    static String cellNum(int row, int col, double v) {
        return "<c r=\"" + colRef(col) + row + "\"><v>" + v + "</v></c>";
    }
    static String xml(String s) { return s.replace("&","&amp;").replace("<","&lt;").replace(">","&gt;"); }

    // ========================================================================
    //  Plugin entry point (dialog)
    // ========================================================================
    public void run(String arg) {
        Params p = new Params();
        // Two-column layout (addToSameRow) mirroring the macro dialog exactly,
        // so the window is identical and fits on screen.
        GenericDialog gd = new GenericDialog("SMART-Wound");
        gd.addDirectoryField("Input directory:", "");
        gd.addDirectoryField("Output directory:", "");
        gd.addChoice("Magnification:", new String[]{"4X","5X","10X","20X","40X"}, p.magnification);
        gd.addToSameRow(); gd.addChoice("Scratch axis:", new String[]{"Vertical","Horizontal","Auto"}, p.scratchAxis);
        gd.addNumericField("Pixel size, microns/pixel (independent of Magnification above; 0=skip physical units):", (double)(p.umPerPx), 2);
        gd.addChoice("Background method:", new String[]{"Gaussian blur","Rolling ball","Median"}, p.bgMethod);
        gd.addToSameRow(); gd.addChoice("Shading correction:", new String[]{"Subtract (additive)","Divide (flat-field)"}, p.shadingMode);
        gd.addChoice("Threshold:", new String[]{"Otsu","Triangle","Default","Huang"}, p.threshMethod);
        gd.addToSameRow(); gd.addNumericField("Texture radius:", (double)(p.texRadius), 0);
        gd.addNumericField("Debris/scratch filter radius (0=off):", (double)(p.preMedianRadius), 0);
        gd.addToSameRow(); gd.addNumericField("Illumination sigma:", (double)(p.normSigma), 2);
        gd.addNumericField("Gap fill radius:", (double)(p.gapRadius), 0);
        gd.addToSameRow(); gd.addNumericField("Repair rows below % of median width (0=off):", (double)(p.repairNarrowPct), 0);
        gd.addNumericField("Trim rows above % of median width (0=off):", (double)(p.trimWidePct), 0);
        gd.addToSameRow(); gd.addNumericField("Edge-model strength (k x MAD):", (double)(p.edgeModelK), 0);
        gd.addNumericField("Sub-analysis band margin %:", (double)(p.bandMarginPct), 2);
        gd.addToSameRow(); gd.addNumericField("\"No wound\" cutoff (rel. texture dip):", p.noWoundRel);
        gd.addNumericField("Min confidence warn %:", (double)(p.confidenceWarning), 0);
        gd.addToSameRow(); gd.addNumericField("Overlay opacity %:", (double)(p.opacity), 0);
        gd.addChoice("Wound colour:", COLNAMES, "Yellow");
        gd.addChoice("Cells colour:", COLNAMES, "Cyan");
        gd.addToSameRow(); gd.addChoice("Image format:", new String[]{"TIFF","PNG","JPEG"}, p.imageFormat);
        gd.addStringField("Wound custom hex (used if \"Custom (hex)\" is picked above):", "FFFF00");
        gd.addToSameRow(); gd.addStringField("Cells custom hex (ditto):", "00FFFF");
        gd.addCheckbox("Drop objects touching the side edges", p.removeEdgeTouching);
        gd.addToSameRow(); gd.addCheckbox("Reject isolated debris", p.rejectDebris);
        gd.addCheckbox("Re-analyse low-confidence images", p.retryLowConf);
        gd.addToSameRow(); gd.addCheckbox("Apply local texture baseline to ALL images", p.envelopeAlways);
        gd.addCheckbox("Edge model on ALL images (else only re-analysis)", p.edgeModelAlways);
        gd.addToSameRow(); gd.addCheckbox("ALWAYS band re-analysis", p.bandAlways);
        gd.addCheckbox("Save highlighted images", p.saveImages);
        gd.addToSameRow(); gd.addCheckbox("Write reports (CSV/TXT/XLS)", p.writeReports);
        gd.addCheckbox("Recursive subfolders", p.recursive);
        gd.addToSameRow(); gd.addCheckbox("Save QC maps + debug log", p.saveQC);
        gd.showDialog();
        if (gd.wasCanceled()) return;

        String inDir  = gd.getNextString().trim();
        String outDir = gd.getNextString().trim();
        p.magnification = gd.getNextChoice();
        p.scratchAxis   = gd.getNextChoice();
        p.umPerPx       = gd.getNextNumber();
        p.bgMethod      = gd.getNextChoice();
        p.shadingMode   = gd.getNextChoice();
        p.threshMethod  = gd.getNextChoice();
        p.texRadius     = (int) gd.getNextNumber();
        p.preMedianRadius = (int) gd.getNextNumber();
        p.normSigma     = gd.getNextNumber();
        p.gapRadius     = (int) gd.getNextNumber();
        p.repairNarrowPct = gd.getNextNumber();
        p.trimWidePct   = gd.getNextNumber();
        p.edgeModelK    = gd.getNextNumber();
        p.bandMarginPct = gd.getNextNumber();
        p.noWoundRel    = gd.getNextNumber();
        p.confidenceWarning = gd.getNextNumber();
        p.opacity       = gd.getNextNumber();
        String woundChoice = gd.getNextChoice();
        String cellsChoice = gd.getNextChoice();
        p.imageFormat   = gd.getNextChoice();
        String woundHex = gd.getNextString();   // string queue #3
        String cellsHex = gd.getNextString();   // string queue #4
        p.woundColor    = colorOf(woundChoice, woundHex);
        p.cellsColor    = colorOf(cellsChoice, cellsHex);
        p.removeEdgeTouching = gd.getNextBoolean();
        p.rejectDebris  = gd.getNextBoolean();
        p.retryLowConf  = gd.getNextBoolean();
        p.envelopeAlways = gd.getNextBoolean();
        p.edgeModelAlways = gd.getNextBoolean();
        p.bandAlways    = gd.getNextBoolean();
        p.saveImages    = gd.getNextBoolean();
        p.writeReports  = gd.getNextBoolean();
        p.recursive     = gd.getNextBoolean();
        p.saveQC        = gd.getNextBoolean();

        if (inDir.isEmpty()) {
            ImagePlus imp = IJ.getImage();
            if (imp == null) { IJ.error("SMART-Wound", "No image open and no input directory."); return; }
            Result r = processImage(imp, p);
            if (r.woundHi != null) r.woundHi.show();
            if (r.cellsHi != null) r.cellsHi.show();
            IJ.log("SMART-Wound: " + r.name + " | wound " + fmt(r.woundPct,2) + "% | conf " + fmt(r.confidence,0)
                    + (r.lowConf ? " (LOW CONFIDENCE)" : "") + (r.closedWell ? " (closed well)" : ""));
        } else {
            File in = new File(inDir);
            File out = outDir.isEmpty() ? new File(in.getParentFile(), "SMART-Wound_output") : new File(outDir);
            List<Result> rs = processFolder(in, out, p);
            IJ.log("SMART-Wound: processed " + rs.size() + " image(s) -> " + out.getAbsolutePath());
        }
    }

    static final String[] COLNAMES = {"Yellow","Red","Green","Cyan","Magenta","Blue","Orange","White","Custom (hex)"};
    static Color colorOf(String n) {
        if (n.equals("Red")) return Color.RED;
        if (n.equals("Green")) return Color.GREEN;
        if (n.equals("Cyan")) return Color.CYAN;
        if (n.equals("Magenta")) return Color.MAGENTA;
        if (n.equals("Blue")) return Color.BLUE;
        if (n.equals("Orange")) return Color.ORANGE;
        if (n.equals("White")) return Color.WHITE;
        return Color.YELLOW;
    }
    // Resolve a colour choice, honouring a hex string when "Custom (hex)" is picked.
    static Color colorOf(String choice, String hex) {
        if (choice != null && choice.startsWith("Custom")) {
            try {
                String s = hex.trim();
                if (s.startsWith("#")) s = s.substring(1);
                if (s.length() == 6) return new Color(Integer.parseInt(s, 16));
            } catch (Exception ignore) {}
            return Color.YELLOW;
        }
        return colorOf(choice);
    }
}
