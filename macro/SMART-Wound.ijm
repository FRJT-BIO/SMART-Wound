// =============================================================================
// SMART-Wound - texture-based wound / scratch-assay quantification (ImageJ macro)
//
// SMART-Wound (Scratch area Measurement and Analysis for Repair Tracking in
// Wound Healing Assay) segments and quantifies the cell-free area in in-vitro
// wound-healing (scratch) assays from phase-contrast microscopy, using a
// continuity-tracked, texture-based margin detector with image-adaptive
// plausibility checks and a per-image confidence score that flags uncertain
// frames for manual review without halting batch processing.
//
// Written natively in the ImageJ macro language; requires only a standard
// ImageJ/Fiji installation (no extra plugins or dependencies).
//
// INSTALL / RUN (either route):
//   A) Copy this file into the ImageJ/Fiji "macros" folder, restart, and run it
//      from  Plugins > Macros > SMART-Wound.
//   B) Or, without moving the file:  Plugins > Macros > Install...  to add it to
//      the menu, or  Plugins > Macros > Run...  to run it once.
//
// This macro and the companion SMART-Wound_.jar plug-in implement the same
// pipeline and produce the same measurements - use whichever you prefer.
//
// License: GNU General Public License v3.0 (GPL-3.0).
// (c) 2024-2026 Francisco Rafael Jimenez-Trinidad and contributors.
// Project:  https://github.com/FRJT-BIO/SMART-Wound
// =============================================================================

var imgList;      // GLOBAL - usado por collectImages()/collectInto() (recursivo)
var rName;
var rPx;
var rUm2;
var rPct;
var rMag;
var rConfidence;
var rRemovedObjects;
var rLowConf;
var repairedRows;   // GLOBAL - set by repairWidthProfile(), read by calculateConfidence()
var bandLo; var bandHi;   // GLOBAL - sub-analysis band from the previous pass
var nTilesUsed;                                    // GLOBAL - v5.6 band-per-tile
var tileY0; var tileY1;                            // GLOBAL - row range of each tile (results applied here)
var tileY0Pad; var tileY1Pad;                       // GLOBAL - v5.7: padded row range used only to gather profile/threshold statistics
var tileCoreLo; var tileCoreHi;                     // GLOBAL - v5.7b: tight wound-only run (no margin), used for the Otsu histogram
var closedRow;                                      // GLOBAL - v5.9: per-row closed flag, finer grain than the band tiles (catches a short closed stretch in the MIDDLE of an otherwise-open wound, which a ~200px tile average can wash out)
var tileBandLo; var tileBandHi;                    // GLOBAL - band per tile (-1,-1 = none)
var tileClosed;                                    // GLOBAL - rel_min > noWoundRel -> tile closed
var closedWell;   // GLOBAL - hasWound() said the scratch has fully closed
var woundConfirmedOpen;  // GLOBAL - v5.23: pass 1 already confirmed the well
                          // is open, so pass 2 can skip re-running hasWound()
var areaPass1;    // GLOBAL - set by processCurrent(), read inside segmentPass()
                   // for the mini-wound-relaxed cutoff/floor logic. Learned
                   // the hard way (v5.23 woundConfirmedOpen bug): a variable
                   // shared across functions in this macro MUST be declared
                   // with var at the top level or it silently fails to persist.
var useBand;              // GLOBAL - segmentPass() sets it, buildProbabilityMask() reads it.
                          // MUST be global: they are different functions, and an
                          // ImageJ macro function cannot see another function's
                          // locals. As a plain local this silently evaluated as
                          // undefined, the band was never applied, and the
                          // re-analysis produced byte-identical images. Same class
                          // of bug as the original missing "var imgList".
var axisUsed;       // GLOBAL - set by segmentPass(), read by processCurrent()
var removedObjs;    // GLOBAL - set by segmentPass(), read by processCurrent()

var colors = newArray(
    "Yellow", "Red", "Green", "Cyan", 
    "Magenta", "Blue", "Orange", "White", "Custom (hex)"
);

var doWriteCSV;
var doWriteTXT;  
var doWriteXLS;
var doExportParams;

// ============================================================================
// USER INTERFACE
// ============================================================================

Dialog.create("SMART-Wound");

Dialog.addDirectory("Input directory:", "");
Dialog.addDirectory("Output directory:", "");

Dialog.addChoice("Magnification:", newArray("4X", "5X", "10X", "20X", "40X"), "5X");
Dialog.addToSameRow(); Dialog.addChoice("Scratch axis:", newArray("Vertical", "Horizontal", "Auto"), "Vertical");

Dialog.addNumber("Pixel size, microns/pixel (independent of Magnification above; 0=skip physical units):", 0);

Dialog.addChoice("Background method:", newArray("Gaussian blur", "Rolling ball", "Median"), "Gaussian blur");
Dialog.addToSameRow(); Dialog.addChoice("Shading correction:", newArray("Subtract (additive)", "Divide (flat-field)"), "Subtract (additive)");

Dialog.addChoice("Threshold:", newArray("Otsu", "Triangle", "Default", "Huang"), "Otsu");
Dialog.addToSameRow(); Dialog.addNumber("Texture radius:", 5);

Dialog.addNumber("Debris/scratch filter radius (0=off):", 5);
Dialog.addToSameRow(); Dialog.addNumber("Illumination sigma:", 80);

Dialog.addNumber("Gap fill radius:", 20);
Dialog.addToSameRow(); Dialog.addNumber("Repair rows below % of median width (0=off):", 35);

Dialog.addNumber("Trim rows above % of median width (0=off):", 250);
Dialog.addToSameRow(); Dialog.addNumber("Edge-model strength (k x MAD):", 4);

Dialog.addNumber("Sub-analysis band margin %:", 60);
Dialog.addToSameRow(); Dialog.addNumber("\"No wound\" cutoff (rel. texture dip):", 0.45);

Dialog.addNumber("Min confidence warn %:", 70);
Dialog.addToSameRow(); Dialog.addNumber("Overlay opacity %:", 50);

Dialog.addChoice("Wound colour:", colors, "Yellow");

Dialog.addChoice("Cells colour:", colors, "Cyan");
Dialog.addToSameRow(); Dialog.addChoice("Image format:", newArray("TIFF", "PNG", "JPEG"), "TIFF");

Dialog.addString("Wound custom hex (used if \"Custom (hex)\" is picked above):", "FFFF00");
Dialog.addToSameRow(); Dialog.addString("Cells custom hex (ditto):", "00FFFF");

Dialog.addCheckbox("Drop objects touching the side edges", true);
Dialog.addToSameRow(); Dialog.addCheckbox("Reject isolated debris", true);

Dialog.addCheckbox("Re-analyse low-confidence images", true);
Dialog.addToSameRow(); Dialog.addCheckbox("Apply local texture baseline to ALL images", false);

Dialog.addCheckbox("Edge model on ALL images (else only re-analysis)", false);
Dialog.addToSameRow(); Dialog.addCheckbox("ALWAYS band re-analysis", true);

Dialog.addCheckbox("Save highlighted images", true);
Dialog.addToSameRow(); Dialog.addCheckbox("Write reports (CSV/TXT/XLS)", true);

Dialog.addCheckbox("Recursive subfolders", false);
Dialog.addToSameRow(); Dialog.addCheckbox("Save QC maps + debug log", false);

Dialog.show();

// ---- read back (per-type queues, in dialog order) ----
inputDir = trimSlash(Dialog.getString());
outputDir = trimSlash(Dialog.getString());
woundHex = Dialog.getString();
cellsHex = Dialog.getString();

magLabel = Dialog.getChoice();
scratchAxis = Dialog.getChoice();
bgMethod = Dialog.getChoice();
shadingMode = Dialog.getChoice();
threshMethod = Dialog.getChoice();
woundColName = Dialog.getChoice();
cellsColName = Dialog.getChoice();
imageFormat = Dialog.getChoice();

pxSize = Dialog.getNumber();
texRadius = Dialog.getNumber();
preMedianRadius = Dialog.getNumber();
normSigma = Dialog.getNumber();
gapRadius = Dialog.getNumber();
repairNarrowPct = Dialog.getNumber();
trimWidePct = Dialog.getNumber();
edgeModelK = Dialog.getNumber();
bandMarginPct = Dialog.getNumber();
noWoundRel = Dialog.getNumber();
confidenceWarning = Dialog.getNumber();
opacity = Dialog.getNumber();

removeEdgeTouching = Dialog.getCheckbox();
rejectDebris = Dialog.getCheckbox();
retryLowConf = Dialog.getCheckbox();
envelopeAlways = Dialog.getCheckbox();
edgeModelAlways = Dialog.getCheckbox();
bandAlways = Dialog.getCheckbox();
saveImages = Dialog.getCheckbox();
writeReportsFlag = Dialog.getCheckbox();
recursive = Dialog.getCheckbox();
saveQC = Dialog.getCheckbox();


// ---- fixed internals -------------------------------------------------------
// These were dialog fields until v2.9. They are now pinned to the values that
// were validated on this dataset. Exposing them added 25 extra widgets (the
// dialog grew past the screen and could not be OK'd) and every extra field was
// another chance for the add/get queues to drift out of step - which caused
// several real bugs earlier. Change them here if ever needed.
flatField = (shadingMode == "Divide (flat-field)");
texSigma = 2;
minCellIslandPct = 1.0;      // % of frame: cell islands smaller than this go
minAreaPct = 1.0;            // % of frame: minimum wound area
reconnectPct = 0;            // 1-D closing along the scratch (0 = off)
speckRadius = 1;             // salt/pepper cleanup
smoothBayPct = 50;           // texture-gated bay reclaim
maxBayPct = 0.5;
maxFillSpanPct = 70;         // safety cap on span filling
bayMode = "Smooth bays only (texture)";
edgeSmoothRadiusPx = 20;     // v5.11: window (rows above + below, so ~41 rows
                              // total) for the independent per-edge median
                              // smoothing that replaced repairWidthProfile.
                              // Smaller = follows real jitter/curvature more
                              // closely but smooths less noise; larger =
                              // straighter/smoother edges but risks bridging
                              // across a real short closed stretch if it's
                              // shorter than this radius. 20 was picked as a
                              // starting point, roughly a tenth of a band
                              // tile (200px) - revisit if edges still look
                              // noisy or a short closure gets bridged.
trackWinPx = 60;              // v5.13: window height for continuity-tracked
                               // band detection. Smaller than the old 200px
                               // tiles on purpose - the tracking constraint
                               // (see trackSearchRadiusPx) is what keeps a
                               // narrow window from latching onto noise, so
                               // it can afford to be finer-grained and follow
                               // real curvature/local weakening more closely.
trackSearchRadiusPx = 200;    // v5.13: each window's search is restricted to
                               // +/-this many columns around where the
                               // PREVIOUS window (moving outward from the
                               // clearest anchor window) found the wound.
                               // Verified directly on raw TIFFs: without this
                               // constraint, a weak-but-real dip loses to
                               // unrelated low-texture noise near the frame
                               // edges (vignetting) once the real signal gets
                               // weak enough - the search just needs somewhere
                               // sensible to look instead of the whole frame.
maxCoreHalfWidthPx = 220;     // v5.14: caps how far each window's run-
                               // extension can wander from its tracked
                               // centre (so the widest a candidate band gets
                               // is ~2x this). Without a cap, a window with
                               // no clean second edge nearby can run out to
                               // ~800px, a huge outlier against the normal
                               // 200-400px range - and because every window
                               // pools into ONE global Otsu threshold, a few
                               // such outliers by sheer pixel count bias
                               // that shared threshold against everything
                               // else. 220 was picked from the normal-range
                               // windows measured on 0002/0004 (most topped
                               // out around 400-450px total, i.e. ~200-225
                               // half-width).
tileTargetHeightPx = 200;    // v5.6: band-per-tile. Split the height into
                              // chunks of ~this many rows and derive band +
                              // closed/open from EACH chunk's own 1-D profile,
                              // instead of one band for the whole image. A
                              // curved/drifting wound (or a wound that is
                              // closed at the top and open at the bottom)
                              // needs a band that can move along y; a single
                              // global band is a compromise that fits no
                              // single row well. 200px was picked so a 1460px
                              // frame gets ~7 tiles - enough rows per tile for
                              // a stable profile, few enough tiles that each
                              // still spans a useful chunk of the scratch.
                              //
                              // v5.10: closed/open per tile is now decided
                              // TWO ways - the original rel_min texture-ratio
                              // test above, AND a width test (see
                              // widthCloseFrac in computeBandPerTile): a
                              // narrowed-but-not-fully-gone wound still shows
                              // SOME dip below baseline, so rel_min alone
                              // never catches a tile that's pinching shut
                              // in the middle of an otherwise-open wound -
                              // measured on 0004, rel_min stayed 0.08-0.33
                              // there even at a much finer window. Comparing
                              // each tile's own core width against the
                              // widest OPEN tile in the SAME image catches
                              // it directly, with no fine re-scan needed.
// NOT "All bays": that mode fills every scan line between its own first and
// last wound pixel, so a single stray speck near the frame edge drags the fill
// right across the field. Measured: it left 5-9% of rows spanning almost the
// whole frame (p99 width 1836-1928 px against a true median of ~220), which is
// exactly the "arms" reaching x=[0,1935]. Bay reclaim is now texture-gated, and
// the geometry is handled by repairWidthProfile()/smoothEdgeModel(), which are
// bounded by what neighbouring lines actually measured and so cannot run away.
useTexture = true;           // texture is the only reliable feature here:
useIntensity = false;        // intensity/entropy/edges measure almost the same
useEntropy = false;          // thing (corr 0.72-0.91 on this data) and only
useEdges = false;            // added failure modes when enabled
weightTexture = 1.0; weightIntensity = 0; weightEntropy = 0; weightEdges = 0;
useConfidence = true;
doWriteCSV = writeReportsFlag;
doWriteTXT = writeReportsFlag;
doWriteXLS = writeReportsFlag;
doExportParams = writeReportsFlag;
// woundHex/cellsHex now come from the dialog (custom hex fields above),
// only used if "Custom (hex)" is picked for the wound/cells colour.

// Magnification -> pixel-radius scale factor. Defaults above (texRadius=5,
// normSigma=80, gapRadius=20, speckRadius=1) were tuned at 5X - everything
// scales relative to that, so switching magnification no longer means
// retuning every radius by hand for a different dataset/scope.
magScale = 1.0;
if (magLabel == "4X") magScale = 4.0 / 5.0;
else if (magLabel == "5X") magScale = 1.0;
else if (magLabel == "10X") magScale = 10.0 / 5.0;
else if (magLabel == "20X") magScale = 20.0 / 5.0;
else if (magLabel == "40X") magScale = 40.0 / 5.0;
else magScale = 1.0;
if (magScale <= 0) magScale = 1.0;

texRadius   = maxOf(1, round(texRadius   * magScale));
texSigma    = texSigma * magScale;
normSigma   = normSigma * magScale;
gapRadius   = maxOf(1, round(gapRadius   * magScale));
speckRadius = maxOf(1, round(speckRadius * magScale));
if (preMedianRadius > 0) preMedianRadius = maxOf(1, round(preMedianRadius * magScale));



// ============================================================================
// INITIALIZATION
// ============================================================================

setOption("BlackBackground", true);
roiManager("reset");

rName = newArray(0); rPx = newArray(0); rUm2 = newArray(0);
rPct = newArray(0); rMag = newArray(0); rConfidence = newArray(0);
rRemovedObjects = newArray(0); rLowConf = newArray(0);

if (woundColName == "Custom (hex)") wc = hexToRGB(woundHex); else wc = rgbOf(woundColName);
if (cellsColName == "Custom (hex)") cc = hexToRGB(cellsHex); else cc = rgbOf(cellsColName);
wR = wc[0]; wG = wc[1]; wB = wc[2];
cR = cc[0]; cG = cc[1]; cB = cc[2];

if (imageFormat == "PNG") { imgSaveType = "PNG"; imgExt = ".png"; }
else if (imageFormat == "JPEG") { imgSaveType = "Jpeg"; imgExt = ".jpg"; }
else { imgSaveType = "Tiff"; imgExt = ".tif"; }

woundDir = ""; cellsDir = ""; qcDir = "";
if (outputDir != "") {
    if (!File.exists(outputDir)) File.makeDirectory(outputDir);
    if (saveImages) {
        woundDir = outputDir + "/Wound_Area_Highlighted/";
        cellsDir = outputDir + "/Cells_Highlighted/";
        File.makeDirectory(woundDir);
        File.makeDirectory(cellsDir);
    }
    if (saveQC) {
        qcDir = outputDir + "/QC_Maps/";
        File.makeDirectory(qcDir);
    }
}

// ============================================================================
// MAIN PROCESSING LOOP
// ============================================================================

if (inputDir == "") {
    if (nImages == 0) {
        showMessage("SMART-Wound", "No image is open and no input directory was given.");
        exit;
    }
    setBatchMode(true);
    processCurrent(getTitle(), woundDir, cellsDir);
    if (outputDir != "") writeReports(outputDir);
    setBatchMode(false);
    closeROIManager();
    if (rPct.length > 0) showMessage("SMART-Wound", "Active image analysed.\nWound area: " + rPct[0] + "% of frame");
    else showMessage("SMART-Wound", "Could not analyse the active image (check the Log window).");
} else {
    if (!File.isDirectory(inputDir)) {
        showMessage("SMART-Wound", "The input directory does not exist:\n" + inputDir); exit;
    }
    if (outputDir == "") {
        parent = File.getParent(inputDir);
        if (parent == "" || parent == "0") parent = inputDir;
        outputDir = parent + "/SMART-Woundoutput";
        if (!File.exists(outputDir)) File.makeDirectory(outputDir);
        if (saveImages) {
            woundDir = outputDir + "/Wound_Area_Highlighted/";
            cellsDir = outputDir + "/Cells_Highlighted/";
            File.makeDirectory(woundDir);
            File.makeDirectory(cellsDir);
        }
        if (saveQC) {
            qcDir = outputDir + "/QC_Maps/";
            File.makeDirectory(qcDir);
        }
    }
    
    list = collectImages(inputDir, recursive);
    if (list.length == 0) {
        showMessage("SMART-Wound", "No image files were found in:\n" + inputDir); exit;
    }
    
    setBatchMode(true);
    print("SMART-Wound - Starting processing...");
    print("Images found: " + list.length);
    
    for (i = 0; i < list.length; i++) {
        open(list[i]);
        processCurrent(File.getName(list[i]), woundDir, cellsDir);
    }
    
    setBatchMode(false);
    writeReports(outputDir);
    closeROIManager();
    showMessage("SMART-Wound", "Batch processing complete (" + list.length + " image(s)).\nResults in:\n" + outputDir);
}

// =============================================================================
// CORE PROCESSING FUNCTION
// =============================================================================

function processCurrent(name, woundDir, cellsDir) {
    srcID = getImageID();
    srcTitle = getTitle();
    getDimensions(imgW, imgH, channels, slices, frames);
    imgArea = imgW * imgH;
    minAreaPx = (minAreaPct / 100.0) * imgArea;

    // ---- ADAPTIVE TWO-PASS ----------------------------------------------
    // Pass 1 = your normal settings. If it scores below the confidence
    // threshold, pass 2 re-analyses THE SAME frame restricted to a band around
    // the coarse wound, which is the measurably better method on these images.
    // Only frames that need it pay the cost; a clean frame stops after pass 1.
    //
    // IMPORTANT - pass 2 REPLACES pass 1, it does not compete with it on score.
    // Letting the confidence score pick the winner was wrong and actively
    // harmful: that score is a heuristic about band SHAPE, and it is gameable
    // in both directions. It happily gave ~95 to a mask that swallowed 64% of
    // the frame (a whole-frame blob is a perfectly uniform "band"), and then it
    // REJECTED the band re-analysis on 0002 because that result's width CV was
    // marginally higher (0.50 vs 0.45 => score 37 vs 45) even though the band
    // result is the more trustworthy one. So the score is used ONLY to decide
    // WHETHER to re-analyse and to flag the frame for review - never to choose
    // between methods. The band pass wins by construction, because it is the
    // one that removed the far-side cell population from the threshold's
    // histogram, which is the actual defect being corrected.
    bandLo = -1; bandHi = -1; areaPass1 = 0; closedWell = false; nTilesUsed = 0;
    woundConfirmedOpen = false;
    // v5.10: closedRow[] must exist BEFORE the first calculateConfidence()
    // call - pass 1 scores confidence before computeBandPerTile() (which
    // normally builds this array) has run even once for this image. Leaving
    // it undefined there is an undeclared-variable error, which under Xvfb
    // shows as a silent hang (blocking error dialog) rather than a crash.
    closedRow = newArray(imgH);
    for (crInit = 0; crInit < imgH; crInit++) closedRow[crInit] = 0;
    bestConf = -1; bestRemoved = 0; bestAxis = scratchAxis;
    bestPass = 1; bestRepaired = 0;
    nPasses = 1;
    if (retryLowConf || bandAlways) nPasses = 2;

    for (pass = 1; pass <= nPasses; pass++) {
        segmentPass(srcID, imgW, imgH, imgArea, pass);
        if (!isOpen("wound")) continue;
        if (useConfidence) cNow = calculateConfidence("wound", imgW, imgH, axisUsed);
        else cNow = 100;
        // Adopt the latest pass - BUT never let a re-analysis destroy a result.
        // Pass 2 supersedes pass 1 (it is the more trustworthy method), yet a
        // refinement that collapses the wound to a sliver, or doubles it, has
        // clearly gone wrong rather than "improved" anything: on 0002_T12 the
        // band pass wiped the wound out entirely (0.01% against a real ~8%).
        // A refinement may refine; it may not delete. If it returns something
        // implausible next to what we already had, we keep what we had and flag
        // the frame for review instead.
        aNow = woundArea("wound");
        adopt = true;
        if (pass > 1) {
            // ABSOLUTE plausibility, not relative to pass 1.
            // The first version of this guard compared pass 2 against pass 1 and
            // rejected anything under 30% of it. That was wrong for the very case
            // it mattered: on 0002_T12 pass 1 was badly over-segmented at 33%, so
            // the band pass's CORRECT 6.95% (true ~8%) looked like a "collapse"
            // and was thrown away. Pass 1 is precisely the result we do not
            // trust - it cannot be the yardstick. Judge pass 2 on its own terms:
            // a scratch wound is neither a handful of pixels nor most of the well.
            aPct = aNow * 100.0 / (imgW * imgH);
            // v5.24: the 0.3% floor assumes a normal-sized scratch - correct
            // for that case (see the note above), but on a T24-style mini-
            // wound it does the exact same wrong thing this whole guard was
            // built to avoid: it uses an absolute number tuned for one wound
            // scale to reject a result at a completely different, legitimately
            // much smaller scale. Measured on 0001 T24: pass 1 already found
            // only ~1.1% area (our existing "this is a mini-wound frame"
            // signal, same one that relaxes the closed-tile cutoff above) - in
            // that regime a real residual gap can genuinely be under 0.3%, so
            // reuse the same signal to relax the floor here too instead of
            // guessing a second constant.
            aPctFloor = 0.3;
            miniWoundRegime = ((areaPass1 * 100.0 / (imgW * imgH)) < 8.0);
            if (miniWoundRegime) aPctFloor = 0.02;
            reject = false;
            rejectReason = "";
            if (!miniWoundRegime && (aPct < aPctFloor || aPct > 60)) {
                reject = true;
                rejectReason = "implausible area " + d2s(aPct,2) + "% [floor=" + aPctFloor + "%]";
            } else if (miniWoundRegime && aPct > 60) {
                reject = true;
                rejectReason = "implausible area " + d2s(aPct,2) + "%";
            } else if (miniWoundRegime && aNow > 0) {
                // v5.25/26: in the mini-wound regime, DON'T reject pass 2 for
                // being small - even ~0% is a legitimate answer here (pass 2
                // is the method we trust; see the note above this block), and
                // silently falling back to pass 1 just because pass 2 found
                // "too little" defeats the entire point for exactly the
                // frames this was built for. Measured on 0002 T24: raw
                // texture confirms no real dip anywhere in the central band
                // (rel_min 0.36-0.55 throughout, no clear signal) - pass 2's
                // ~0% is very plausibly the MORE correct answer, and pass 1's
                // 1.88% (scattered across a huge, noise-shaped bounding box)
                // is exactly the kind of result this whole guard exists to
                // not trust. Only remaining check: if pass 2 DID find
                // something, it must be reasonably compact, not scattered -
                // a handful of noise specks can add up to the same pixel
                // count as one real, compact gap (measured on 0001 T24
                // before the colour-threshold in the verification script was
                // fixed: the underlying mask was already fine at 85% fill in
                // a tight 39x42 box - this check is a genuine guard for a
                // truly scattered case, not a redundant one).
                selectWindow("wound");
                run("Select None");
                setThreshold(255, 255);
                run("Create Selection");
                getSelectionBounds(bbx, bby, bbw, bbh);
                run("Select None");
                fillRatio = aNow / maxOf(1, bbw * bbh);
                if (fillRatio < 0.30) {
                    reject = true;
                    rejectReason = "scattered mini-wound, fill=" + d2s(fillRatio*100,1) + "% of its box [" + bbw + "x" + bbh + "]";
                }
            }
            if (reject) {
                adopt = false;
                print("     (re-analysis DISCARDED: " + rejectReason + ")");
                bestConf = minOf(bestConf, confidenceWarning - 1);
            }
        }
        if (pass == 1) areaPass1 = aNow;
        if (adopt) {
            bestConf = cNow; bestRemoved = removedObjs; bestAxis = axisUsed;
            bestPass = pass; bestRepaired = repairedRows;
            closeIfOpen("wound_best");
            selectWindow("wound");
            run("Duplicate...", "title=wound_best");
        }
        if (pass < nPasses && isOpen("wound")) {
            // v5.20: for an almost-fully-healed frame (T24-style, a small
            // residual gap rather than a real scratch), pass 1's OWN crude
            // area already tells us we're in that regime before pass 2 ever
            // runs. In that specific case only, relax how easily a window
            // gets called "closed" - a tiny residual gap sits right at the
            // same ambiguous rel_min range we've seen genuinely-closed
            // stretches sit at, so the ordinary cutoff can swallow it along
            // with the real closure. Scoped to areaPass1Frac<8% specifically
            // so this never touches a normal T00/T12-sized wound - that's
            // what kept the earlier width-based closure attempt from being
            // safe to ship (see v5.10-5.14 notes), and this sidesteps the
            // same trap by only ever making DETECTION more permissive, never
            // touching the band-merging/particle logic that broke then.
            effectiveNoWoundRel = noWoundRel;
            areaPass1Frac = areaPass1 / (imgW * imgH);
            if (pass == 1 && areaPass1Frac < 0.08) {
                effectiveNoWoundRel = noWoundRel + 0.08;
                print("     (pass1 area=" + d2s(areaPass1Frac*100,1) + "% very small -> closed-cutoff relaxed " + noWoundRel + "->" + effectiveNoWoundRel + " to avoid losing a residual mini-wound)");
            }
            computeBandTracked(imgW, imgH, axisUsed, bandMarginPct, effectiveNoWoundRel, trackWinPx, trackSearchRadiusPx);
        }
        closeIfOpen("wound");
        closeIfOpen("texture"); closeIfOpen("intensity"); closeIfOpen("entropy");
        closeIfOpen("edge"); closeIfOpen("corrected"); closeIfOpen("mask");
        closeIfOpen("abstex"); closeIfOpen("texQC");
        // Stop early only if the frame already looks fine AND we are not being
        // told to band-analyse everything. Note the early stop leans on the
        // confidence score, which is a rough heuristic - "Always band" bypasses
        // it entirely if you would rather not trust it.
        if (!bandAlways && bestConf >= confidenceWarning) pass = nPasses + 1;
    }

    if (!isOpen("wound_best")) {
        // A well whose scratch has fully closed is a CORRECT zero, not a
        // doubtful one - hasWound() established there is no texture dip at all,
        // which is a positive finding. Flagging every healed 24 h well for
        // manual review would bury the genuinely suspect frames in noise. Only
        // a zero we cannot explain gets flagged.
        if (closedWell) {
            print("  -> " + name + " | Wound area: 0.00% of frame (well closed)");
            rConfidence = Array.concat(rConfidence, "100");
            rLowConf = Array.concat(rLowConf, "0");
            // A healed well is a RESULT, not a skip: it must still produce the
            // highlighted images so the series stays complete and every frame
            // can be eyeballed. Empty wound mask -> no wound overlay, and the
            // cells overlay covers the whole field, which is exactly the truth.
            if (saveImages) {
                newImage("wound", "8-bit black", imgW, imgH, 1);
                fillBlend(srcID, "wound", 0, wR, wG, wB, opacity, "wound_hi");
                fillBlend(srcID, "wound", 1, cR, cG, cB, opacity, "cells_hi");
                base = stripExt(name);
                if (woundDir != "") {
                    if (isOpen("wound_hi")) { selectWindow("wound_hi"); saveAs(imgSaveType, woundDir + base + "_Analyzed" + imgExt); close(); }
                    if (isOpen("cells_hi")) { selectWindow("cells_hi"); saveAs(imgSaveType, cellsDir + base + "_Analyzed" + imgExt); close(); }
                }
                closeIfOpen("wound_hi"); closeIfOpen("cells_hi"); closeIfOpen("wound");
            }
        } else {
            print("  WARNING: No wound detected in " + name);
            rConfidence = Array.concat(rConfidence, "0");
            rLowConf = Array.concat(rLowConf, "1");
        }
        rName = Array.concat(rName, name); rPx = Array.concat(rPx, "0");
        rUm2 = Array.concat(rUm2, "0"); rPct = Array.concat(rPct, "0");
        rRemovedObjects = Array.concat(rRemovedObjects, "0");
        if (magLabel == "") rMag = Array.concat(rMag, "NA"); else rMag = Array.concat(rMag, magLabel);
        // A frame with no wound still has to come out as an analysed image, or
        // a healed 24 h timepoint silently vanishes from the output set and the
        // time course looks like it has holes in it. There is simply nothing to
        // paint as wound: the whole field is cells.
        if (saveImages && woundDir != "") {
            newImage("__nowound", "8-bit black", imgW, imgH, 1);   // empty wound mask
            if (closedWell) { kR2 = cR; kG2 = cG; kB2 = cB; sfx = ""; }
            else            { kR2 = 255; kG2 = 0; kB2 = 255; sfx = "_LOWCONF"; }
            fillBlend(srcID, "__nowound", 1, kR2, kG2, kB2, opacity, "cells_hi");
            fillBlend(srcID, "__nowound", 0, wR, wG, wB, opacity, "wound_hi");
            closeIfOpen("__nowound");
            b2 = stripExt(name);
            if (isOpen("wound_hi")) { selectWindow("wound_hi"); saveAs(imgSaveType, woundDir + b2 + "_Analyzed" + sfx + imgExt); close(); }
            if (isOpen("cells_hi")) { selectWindow("cells_hi"); saveAs(imgSaveType, cellsDir + b2 + "_Analyzed" + sfx + imgExt); close(); }
        }
        saveQCMaps(name);
        closeIfOpen("probability"); closeIfOpen("probQC");
        if (isOpen(srcTitle)) close();
        return;
    }

    selectWindow("wound_best"); rename("wound");
    axis = bestAxis; removed = bestRemoved; repairedRows = bestRepaired;
    confidence = bestConf;
    if (retryLowConf && bestPass == 2) print("     (re-analysed with reinforced shading correction)");


    selectWindow("wound");
    getHistogram(values, counts, 256);
    woundPx = counts[255];
    woundPct = 100 * woundPx / imgArea;
    
    rName = Array.concat(rName, name); rPx = Array.concat(rPx, "" + woundPx);
    if (pxSize > 0) rUm2 = Array.concat(rUm2, d2s(woundPx * pxSize * pxSize, 2));
    else            rUm2 = Array.concat(rUm2, "NA");
    rPct = Array.concat(rPct, d2s(woundPct, 3));
    rRemovedObjects = Array.concat(rRemovedObjects, "" + removed);
    if (magLabel == "") rMag = Array.concat(rMag, "NA"); else rMag = Array.concat(rMag, magLabel);
    print("  -> " + name + " | Wound area: " + d2s(woundPct, 2) + "% of frame | Axis: " + axis + " | conf: " + d2s(confidence, 0));
    
    if (useConfidence) confidence = calculateConfidence("wound", imgW, imgH, axis); else confidence = 100;
    rConfidence = Array.concat(rConfidence, d2s(confidence, 2));
    lowConf = (useConfidence && confidence < confidenceWarning);
    if (lowConf) rLowConf = Array.concat(rLowConf, "1"); else rLowConf = Array.concat(rLowConf, "0");
    
    if (saveImages) {
        // Low-confidence images get a distinct, fixed "alert" palette
        // (independent of your normal wound/cell colour choice) and a
        // "_LOWCONF" filename suffix, so they stand out for manual review
        // instead of silently blending in with everything else.
        if (lowConf) {
            hR = 255; hG = 0;   hB = 0;      // alert wound colour: red
            kR = 255; kG = 0;   kB = 255;    // alert cell colour: magenta
            suffix = "_LOWCONF";
        } else {
            hR = wR; hG = wG; hB = wB;
            kR = cR; kG = cG; kB = cB;
            suffix = "";
        }
        fillBlend(srcID, "wound", 0, hR, hG, hB, opacity, "wound_hi");
        fillBlend(srcID, "wound", 1, kR, kG, kB, opacity, "cells_hi");
        base = stripExt(name);
        if (woundDir != "") { 
            if(isOpen("wound_hi")) { selectWindow("wound_hi"); saveAs(imgSaveType, woundDir + base + "_Analyzed" + suffix + imgExt); close(); }
            if(isOpen("cells_hi")) { selectWindow("cells_hi"); saveAs(imgSaveType, cellsDir + base + "_Analyzed" + suffix + imgExt); close(); }
        } else {
            closeIfOpen("wound_hi"); closeIfOpen("cells_hi");
        }
    }
    
    saveQCMaps(name);
    closeIfOpen("probQC");
    
    closeIfOpen("texture"); closeIfOpen("intensity"); closeIfOpen("entropy"); closeIfOpen("edge");
    closeIfOpen("texQC");
    closeIfOpen("corrected"); closeIfOpen("probability"); closeIfOpen("mask"); closeIfOpen("wound");
    if (isOpen(srcTitle)) { selectWindow(srcTitle); close(); }
}

// Optional QC export: saves the intermediate maps so segmentation failures
// can actually be SEEN (which step lost the wound) instead of guessed at.
// Duplicates before saveAs because saveAs RENAMES the window to the saved
// filename, which would make the closeIfOpen() cleanup miss the originals and
// leak windows across a 400+ image batch.
function saveQCMaps(name) {
    if (!saveQC || qcDir == "") return;
    qbase = stripExt(name);
    if (isOpen("texture")) { selectWindow("texture"); run("Duplicate...", "title=__qc"); resetMinAndMax(); run("8-bit"); saveAs("PNG", qcDir + qbase + "_1_texture.png"); close(); }
    if (isOpen("probQC"))  { selectWindow("probQC");  run("Duplicate...", "title=__qc"); saveAs("PNG", qcDir + qbase + "_2_probability.png"); close(); }
    if (isOpen("wound"))   { selectWindow("wound");   run("Duplicate...", "title=__qc"); saveAs("PNG", qcDir + qbase + "_3_woundmask.png"); close(); }
    else if (isOpen("mask")) { selectWindow("mask"); run("Duplicate...", "title=__qc"); saveAs("PNG", qcDir + qbase + "_3_cellmask_NOWOUND.png"); close(); }
}

function segmentPass(srcID, imgW, imgH, imgArea, pass) {
    // Pass 2 escalation: the failing frames are the shadowed ones, so swap in
    // rolling-ball background (ImageJ's uneven-illumination workhorse), halve
    // the illumination sigma so finer shading is removed too, and lean harder
    // on the median to kill halo speckle.
    bgM = bgMethod; nSig = normSigma; medR = preMedianRadius; ffield = flatField;
    useEnvelope = envelopeAlways;
    useEdgeModel = edgeModelAlways;
    useBand = false;
    if (pass == 2) {
        // Pass-2 escalation: normalise the texture against its own local
        // baseline (see normalizeTextureEnvelope). Measured on the real 12h
        // frames: the cells on one side of the frame carry texture 13-16 while
        // the cells on the other side carry only 7-10 - an optical drift of
        // nearly 2x across the field. A single global Otsu lands at ~12.4,
        // right BETWEEN the two, so the whole weaker half falls under the
        // threshold and gets called wound. That is the entire bug: not shadow,
        // not halo - one global threshold cannot serve two different baselines.
        //
        // NOTE: flat-field DIVISION was tried here and made things much worse
        // (0001_T12: 63.6% wound vs 20.3% with plain subtraction - matching the
        // 64.7% over-detection seen in practice). The reason is that the
        // "shadow" is largely the WOUND ITSELF: bare substrate is bright in
        // phase contrast and the wound is ~1000 px wide, far wider than the
        // sigma-80 blur, so the background estimate swallows the wound and
        // dividing by it destroys the signal. Subtraction is kept.
        bgM = "Gaussian blur";
        nSig = normSigma;
        medR = maxOf(medR, 3);
        ffield = false;
        useEnvelope = true;
        useEdgeModel = true;
        useBand = true;
    }
    minAreaPx = (minAreaPct / 100.0) * imgArea;

    selectImage(srcID);
    run("Duplicate...", "title=original_copy");
    run("32-bit");
    // BUG FIXED EARLIER: this used to blur "original_copy" IN PLACE and only
    // THEN duplicate it into "background" - so both windows ended up being the
    // same blurred image, and Subtracting one from the other produced an
    // all-zero "corrected" image, i.e. 0.00% wound on every image. Duplicate
    // the SHARP copy FIRST, estimate the background on that copy only, then
    // subtract it from the still-sharp original.
    run("Duplicate...", "title=background");
    selectWindow("background");
    // Background estimator, mirroring Angio-CLEAN v3.0's "Background method".
    // Gaussian is a weighted MEAN, so debris/bright specks drag the estimate
    // toward themselves and leave a halo around every speck - that halo then
    // reads as texture and becomes a false wound/artifact. Median ignores
    // outliers by construction, so specks don't contaminate it. Rolling ball
    // is ImageJ's classic uneven-illumination correction.
    if (bgM == "Rolling ball") {
        run("Subtract Background...", "rolling=" + nSig + " create");
    } else if (bgM == "Median") {
        run("Median...", "radius=" + nSig);
    } else {
        run("Gaussian Blur...", "sigma=" + nSig);
    }
    if (ffield) {
        // Flat-field: divide by the illumination estimate instead of subtracting
        // it. +1 first so a near-black background can never divide by zero.
        selectWindow("background"); run("Add...", "value=1");
        imageCalculator("Divide create 32-bit", "original_copy", "background");
        rename("corrected");
        run("Multiply...", "value=100");     // back to a sane numeric range
    } else {
        imageCalculator("Subtract create 32-bit", "original_copy", "background");
        rename("corrected");
    }
    closeIfOpen("background"); closeIfOpen("original_copy");
    
    if (useTexture) {
        selectWindow("corrected");
        run("Duplicate...", "title=texture");
        // Median pre-filter: removes isolated debris specks AND thin plate
        // scratches BEFORE the variance step. A speck or a scratch line is
        // both just a small-in-cross-section high-contrast object - variance
        // sees either as strong "texture" and calls it a cell. A median
        // filter erases anything narrower than its radius regardless of how
        // long it is (a scratch line included, no matter how far it runs),
        // while leaving cell-scale (much wider) structure intact; a Gaussian
        // cannot do this, it just smears the artifact around instead of
        // removing it. v5.17: default radius raised 2->5 - 2px wasn't
        // reliably wider than a plate scratch, so scratches were surviving
        // and getting read as cells inside the wound band.
        if (medR > 0) run("Median...", "radius=" + medR);
        run("Variance...", "radius=" + texRadius);
        run("Square Root");
        run("Gaussian Blur...", "sigma=" + texSigma);
        // Keep an ABSOLUTE copy before normalisation - fillSmoothBays() needs
        // it to tell "real cell-free substrate" apart from "faint/out-of-focus
        // cells" (a normalised map cannot do that). Restored from v1.9.
        if (bayMode == "Smooth bays only (texture)" && smoothBayPct > 0) { run("Duplicate...", "title=abstex"); selectWindow("texture"); }
        // Keep the texture map alive for the validity check in
        // calculateConfidence(): it is the only way to ask whether what we
        // called "wound" is ACTUALLY cell-free, rather than just band-shaped.
        // v5.23 perf: hasWound() now scans ~15 small windows (v5.20/21,
        // needed to catch a weak localised residual gap) instead of one
        // whole-frame profile - real cost, and this function used to run
        // again from scratch on pass 2 even though pass 1 already answered
        // the exact same question ("does this image have a wound at all")
        // moments earlier. Skip the repeat scan once pass 1 has already
        // confirmed the well is open; only re-run it if pass 1 hasn't run
        // yet this image.
        if (woundConfirmedOpen) {
            // already known open from pass 1 - skip straight past the check
        } else if (!hasWound("texture", imgW, imgH, scratchAxis, noWoundRel)) {
            // Healed well: stop here rather than let a threshold invent a wound.
            closeIfOpen("texture"); closeIfOpen("abstex"); closeIfOpen("corrected");
            closeIfOpen("intensity"); closeIfOpen("entropy"); closeIfOpen("edge");
            print("     (no wound: the well is closed)");
            closedWell = true;
            axisUsed = scratchAxis; removedObjs = 0;
            return;
        } else {
            woundConfirmedOpen = true;
        }
        if (useEnvelope) normalizeTextureEnvelope("texture", imgW, imgH, scratchAxis);
        closeIfOpen("texQC");
        selectWindow("texture"); run("Duplicate...", "title=texQC");
        selectWindow("texture");
        // NOTE: no LOCAL divisive normalisation here. That was tried after the
        // background-subtraction fix and never validated in isolation - it is
        // now reverted, so "texture" stays the plain absolute map and gets the
        // standard global normalizeFeature() in buildProbabilityMask(), which
        // is exactly the configuration that was confirmed working.
    }
    
    if (useIntensity) {
        selectWindow("corrected");
        run("Duplicate...", "title=intensity");
        resetMinAndMax(); run("8-bit");
    }
    
    if (useEntropy) {
        selectWindow("corrected");
        run("Duplicate...", "title=entropy");
        run("Gaussian Blur...", "sigma=1");
        if (isOpen("entropy")) run("Entropy...", "radius=5");
    }
    
    if (useEdges) {
        selectWindow("corrected");
        run("Duplicate...", "title=edge");
        run("Find Edges");
    }
    
    if (!buildProbabilityMask()) {
        print("  ERROR: Failed to build the consensus mask in " + name);
        closeIfOpen("texture"); closeIfOpen("intensity"); closeIfOpen("entropy"); 
        closeIfOpen("edge"); closeIfOpen("corrected"); closeIfOpen("abstex"); closeIfOpen("probability"); closeIfOpen("probQC");
        if (isOpen(srcTitle)) close();
        return;
    }
    
    if (saveQC) print("=== " + name + " ===");
    selectWindow("mask");
    dbgCount("after threshold (mask=cells)", "mask");
    run("Maximum...", "radius=" + gapRadius);
    run("Minimum...", "radius=" + gapRadius);
    dbgCount("after gap closing", "mask");
    if (minCellIslandPct > 0) removeSmallIslands((minCellIslandPct / 100.0) * imgArea);
    dbgCount("after removeSmallIslands", "mask");
    run("Fill Holes");
    if (speckRadius > 0) { run("Minimum...", "radius=" + speckRadius); run("Maximum...", "radius=" + speckRadius); }
    dbgCount("after speckle cleanup", "mask");
    
    run("Invert"); run("Fill Holes");
    dbgCount("after Invert (mask=wound)", "mask");
    
    // Detect the scratch axis ONCE and reuse it for every axis-dependent step
    // below (reconnect, central band, bay filling) - previously each step
    // re-detected it independently off different images.
    axis = scratchAxis;
    if (axis == "Auto") axis = detectAxisFromMask("mask", imgW, imgH);
    
    if (reconnectPct > 0) {
        if (axis == "Vertical") axisLength = imgH; else axisLength = imgW;
        L = round((reconnectPct / 100.0) * axisLength);
        if (L > 0) { reconnectAxis(axis, L); run("Fill Holes"); }
        dbgCount("after reconnect", "mask");
    }
    
    // Restrict to the central band BEFORE choosing a particle. Order matters:
    // "Central region only" used to just call keepLargestParticle(), i.e. keep
    // the LARGEST blob, which is NOT the same thing as "central". While the
    // wound is the biggest object that coincides by luck, but once the wound
    // has nearly closed (late timepoints) a random lateral artifact can easily
    // be larger than the real wound, and the macro would then keep the
    // artifact and throw the wound away. Clearing outside the band first means
    // lateral junk is gone before anything competes on size.
    keepBestParticle(imgW, imgH, axis);
    dbgCount("after particle selection", "wound");
    
    
    if (bayMode == "All bays (merge everything)") {
        // Aggressive: fill every scan line between its own first/last wound
        // pixel, merging ALL bays/notches into the wound regardless of their
        // texture. Because each line is only filled between ITS OWN extremes,
        // the wound can never grow beyond the extent it already reached - it
        // only closes indentations eaten into it. Combined with the central
        // band restriction above this is bounded to the scratch region.
        selectWindow("wound");
        fillSpans(imgW, imgH, axis, maxFillSpanPct);
        run("Fill Holes");
        dbgCount("after filling bays", "wound");
    } else if (bayMode == "Smooth bays only (texture)" && smoothBayPct > 0) {
        fillSmoothBays("wound", imgW, imgH, axis, smoothBayPct, maxBayPct);
        dbgCount("after smooth bays", "wound");
    }
    closeIfOpen("abstex");
    
    // v5.11: independent left/right edge smoothing, replacing the old
    // width-based repair (repairWidthProfile, kept below for reference/
    // rollback but no longer called). That approach invalidated any row
    // whose width fell outside [minFracOfMedian,maxFracOfMedian] of the
    // GLOBAL median width and then redrew it from a forward-filled edge
    // model - which is exactly what produced dead-straight repaired
    // stretches (nothing to anchor a genuinely long invalid run) and what
    // fought against genuine local closures (a real zero-width stretch
    // looks identical to a detection failure to that logic, so it kept
    // getting redrawn - see v5.9/5.10 notes above the disabled width-closure
    // block). Smoothing each edge independently with a small per-row median
    // window, using ONLY the valid rows actually inside that window, avoids
    // both failure modes: a row with no valid neighbours nearby simply stays
    // empty (trusted as closed) instead of being bridged from something rows
    // away, and there is no global-width gate for a genuinely narrowing
    // wound to fail.
    repairedRows = 0;
    if (repairNarrowPct > 0 || trimWidePct > 0) {
        smoothEdgesIndependent("wound", imgW, imgH, axis, edgeSmoothRadiusPx);
        dbgCount("after edge smoothing (" + repairedRows + " rows)", "wound");
    }
    // LAST RESORT, difficult frames only: rebuild the outline from the part of
    // the scratch that is behaving. Deliberately NOT run on every image.
    if (useEdgeModel && edgeModelK > 0) {
        smoothEdgeModel("wound", imgW, imgH, axis, edgeModelK);
        dbgCount("after edge model", "wound");
    }
    
    removed = 0;
    if (rejectDebris) removed = removeGeometricDebris("wound", axis);
    dbgCount("after debris rejection", "wound");
    
    removedObjs = removed;
    axisUsed = axis;
}

// ============================================================================
// PROBABILITY & NORMALIZATION ENGINE
// ============================================================================

// IMPORTANT - feature polarity: everything below the mask-building step in
// processCurrent() (the closing/removeSmallIslands/Fill Holes/final Invert
// sequence) is inherited UNCHANGED from v1.9's proven cell-mask pipeline and
// expects the "mask" this function produces to be "high = CELL". By default
// (texture only, global z-score normalisation, Otsu) this reproduces exactly
// the configuration that was confirmed working on most images. Optional
// features (intensity/entropy/edges) are OFF by default; when enabled they
// are blended in by weighted average (NOT the strict consensus/voting that
// was tried and made things worse by over-trimming the wound edges).
// Sub-analysis band (your idea): on the re-analysis, work out the threshold from
// the histogram of a BAND around the coarse wound instead of the whole frame.
//
// This attacks the root cause head on. The cells on one side of these frames
// carry texture 13-16 and on the other side only 7-10, so a whole-frame Otsu
// lands at ~12.4 - BETWEEN the two cell populations - and the weaker half gets
// called wound. Restricting the histogram to a band around the wound removes the
// far-side population from the histogram entirely, so the threshold falls where
// it should: on 0001_T12 it drops 12.39 -> 9.64, i.e. below the weak cells.
//
// Measured (area / width CV), against an independent 1-D profile estimate:
//        ref1D   whole-frame        band
//   0001  12.9%   20.31% CV0.67   13.96% CV0.38
//   0002   8.4%   11.35% CV0.45    9.82%
//   0003   6.6%   24.76% CV0.86   14.08% CV0.64
//   0004  13.4%   14.44% CV0.48   11.89% CV0.43
//
// ONE pass with a 50% margin only. Iterating it twice was tested and shrinks in
// a spiral - each round narrows the band, which narrows the wound, which narrows
// the band (0004 collapsed to 3.02% against a true ~13%). So: one shot, generous
// margin.
// Is there a wound in this frame AT ALL?
//
// Otsu (and every auto-threshold) ALWAYS splits the histogram into two classes.
// Given a fully-healed well - nothing but cells - it cannot answer "there is
// nothing here"; it invents a split and reports a wound that does not exist.
// That is exactly what happens at 24 h once the scratch has closed.
//
// The physical question is simple: does the texture ever drop meaningfully
// below its own LOCAL baseline? A real wound is bare substrate, so its texture
// collapses to a small fraction of the surrounding cells' (measured: rel ~0.08
// -0.34 on frames that do have a wound). A healed well never drops - texture
// stays near its baseline everywhere, rel ~1. So: no dip, no wound. This is
// checked BEFORE thresholding, so no threshold ever gets the chance to invent
// one.
function hasWound(texName, w, h, axis, relCut) {
    if (!isOpen(texName)) return true;
    if (axis != "Vertical") return true;      // profile logic is for a vertical scratch
    // v5.20: scan in small windows and accept if ANY ONE shows a real dip,
    // instead of averaging the texture profile over the WHOLE height into
    // one number. The same dilution problem fixed in computeBandTracked
    // applies here just as much: a small residual gap (a T24-style
    // mini-wound, maybe 100-200 rows tall out of 1460) gets averaged away
    // to near-nothing against 1260+ rows of confluent monolayer, and the
    // whole-frame rel_min never crosses the cutoff even though a real,
    // localised dip exists. This function is the FIRST gate in the
    // pipeline - if it says "closed", segmentPass returns immediately and
    // nothing downstream (including the tile/window-level detection that
    // WOULD have found the small gap) ever runs.
    selectWindow(texName);
    run("Select None");
    winPx = 100;
    nW = round(h / winPx);
    if (nW < 1) nW = 1;
    wH = h / nW;
    // v5.21: only trust a window's dip if it sits reasonably close to the
    // HORIZONTAL CENTER of the frame - a scratch (residual or otherwise) is
    // made down the middle of the well, so that's where any real gap has to
    // be. Measured: without this, the per-window scan (v5.20) picked up
    // vignetting near the top/bottom frame edges - weaker illumination there
    // reads as a texture dip even with nothing wrong - and called a healed
    // well "open" from noise nowhere near the actual scratch line. A window
    // whose minimum falls outside the centre band is ignored for this
    // decision even if its rel_min number would otherwise qualify.
    centerBandFrac = 0.70;   // middle 70% of the width counts as "central"
    xLo = w * (1 - centerBandFrac) / 2.0;
    xHi = w - xLo;
    bestRel = 999;
    for (t = 0; t < nW; t++) {
        y0 = round(t * wH); y1 = round((t + 1) * wH) - 1;
        if (t == nW - 1) y1 = h - 1;
        if (y1 < y0) y1 = y0;
        selectWindow(texName);
        run("Select None");
        makeRectangle(0, y0, w, y1 - y0 + 1);
        pr = getProfile();
        run("Select None");
        n = lengthOf(pr);
        if (n < 64) continue;
        newImage("__hw", "32-bit black", n, 1, 1);
        for (i = 0; i < n; i++) setPixel(i, 0, pr[i]);
        run("Gaussian Blur...", "sigma=15");
        sm2 = newArray(n);
        for (i = 0; i < n; i++) sm2[i] = getPixel(i, 0);
        run("Maximum...", "radius=450");
        run("Gaussian Blur...", "sigma=60");
        ev = newArray(n);
        for (i = 0; i < n; i++) ev[i] = getPixel(i, 0);
        close();
        minRel = 999; minIdx = -1;
        for (i = 0; i < n; i++) {
            if (ev[i] > 0.0001) {
                rr = sm2[i] / ev[i];
                if (rr < minRel) { minRel = rr; minIdx = i; }
            }
        }
        if (minIdx < xLo || minIdx > xHi) continue;   // off-centre - ignore, likely vignetting/edge noise
        if (minRel < bestRel) bestRel = minRel;
    }
    print("     [wound?] minimum relative profile (best " + winPx + "px window, central band) = " + d2s(bestRel, 3) + " (cutoff " + relCut + ")");
    if (bestRel > relCut) return false;
    return true;
}

// v5.13: continuity-tracked band detection, replacing computeBandPerTile()
// below (kept for reference/rollback, no longer called).
//
// The problem with computeBandPerTile: each ~200px tile finds ITS OWN
// unconstrained minimum across the FULL frame width. That's fine when the
// wound's texture dip is clearly the lowest thing in the row - but verified
// directly on the raw TIFFs (bypassing this macro entirely) that when the
// dip is weak (low contrast in that part of the frame, or the wound genuinely
// thinning), the true minimum can be LOWER at an unrelated spot - typically
// near the frame edges (vignetting/illumination falloff) - than at the
// actual, real, but weak wound position. A wide tile then reports "no real
// dip" even though a real (if faint) one exists nearby, because the search
// found the edge noise instead.
//
// Fix: track the wound position across narrower windows, constraining each
// window's search to stay near where the PREVIOUS window found it, starting
// from the window with the clearest (most confident) signal in the whole
// image and working outward in both directions. A weak-but-real dip keeps
// getting followed because the search never looks far enough away to find
// the unrelated edge noise; a genuinely closed stretch still reads as
// closed via the same relCut test, just now on a trustworthy tracked value
// instead of a spurious global minimum.
function computeBandTracked(w, h, axis, marginPct, relCut, winPx, searchRadiusPx) {
    nTilesUsed = 0;
    tileY0 = newArray(0); tileY1 = newArray(0);
    tileBandLo = newArray(0); tileBandHi = newArray(0); tileClosed = newArray(0);
    closedRow = newArray(h);
    for (yyi = 0; yyi < h; yyi++) closedRow[yyi] = 0;
    if (axis != "Vertical") return;
    if (!isOpen("texQC")) return;
    if (winPx < 10) winPx = 10;

    nW = round(h / winPx);
    if (nW < 1) nW = 1;
    wH = h / nW;

    y0arr = newArray(nW); y1arr = newArray(nW);
    smAll = newArray(nW * w); envAll = newArray(nW * w);
    bestI = -1; bestRel = 999;
    // v5.22: same reasoning as hasWound() - restrict the ANCHOR search (the
    // window+column picked as the most-confident starting point for the
    // whole outward tracking pass) to the central band of the frame. The
    // anchor is chosen as the single lowest rel_min anywhere in the image;
    // on a mostly-healed frame the true residual gap is a weak signal, and
    // an unconstrained search can lock onto a stronger-looking edge/
    // vignetting artifact instead - then tracks outward from THAT wrong
    // starting point for the rest of the image. Once a real anchor is
    // established, the outward search stays naturally constrained by
    // trackSearchRadiusPx already; it's only this initial pick that had no
    // such guard.
    centerBandFrac = 0.70;
    xLoC = w * (1 - centerBandFrac) / 2.0;
    xHiC = w - xLoC;

    for (t = 0; t < nW; t++) {
        y0 = round(t * wH); y1 = round((t + 1) * wH) - 1;
        if (t == nW - 1) y1 = h - 1;
        if (y1 < y0) y1 = y0;
        y0arr[t] = y0; y1arr[t] = y1;

        selectWindow("texQC");
        run("Select None");
        makeRectangle(0, y0, w, y1 - y0 + 1);
        prof = getProfile();
        run("Select None");
        n = lengthOf(prof);

        newImage("__trk", "32-bit black", n, 1, 1);
        for (i = 0; i < n; i++) setPixel(i, 0, prof[i]);
        run("Gaussian Blur...", "sigma=15");
        sm = newArray(n);
        for (i = 0; i < n; i++) sm[i] = getPixel(i, 0);
        run("Maximum...", "radius=450");
        run("Gaussian Blur...", "sigma=60");
        env = newArray(n);
        for (i = 0; i < n; i++) env[i] = getPixel(i, 0);
        close();

        gmin = 999;
        for (i = 0; i < n; i++) {
            if (env[i] > 0.0001 && i >= xLoC && i <= xHiC) {
                r = sm[i] / env[i];
                if (r < gmin) gmin = r;
            }
        }
        base = t * w;
        for (i = 0; i < n; i++) { smAll[base + i] = sm[i]; envAll[base + i] = env[i]; }
        if (gmin < bestRel) { bestRel = gmin; bestI = t; }
    }
    if (bestI < 0) return;

    trackX = newArray(nW); trackRel = newArray(nW);
    base = bestI * w;
    gmin = 999; gidx = round(w / 2);
    for (i = 0; i < w; i++) { if (envAll[base + i] > 0.0001 && i >= xLoC && i <= xHiC) { r = smAll[base + i] / envAll[base + i]; if (r < gmin) { gmin = r; gidx = i; } } }
    trackX[bestI] = gidx; trackRel[bestI] = gmin;

    cx = gidx;
    for (t = bestI - 1; t >= 0; t--) {
        lo = maxOf(0, cx - searchRadiusPx); hi = minOf(w - 1, cx + searchRadiusPx);
        base = t * w;
        lmin = 999; lidx = lo;
        for (i = lo; i <= hi; i++) { if (envAll[base + i] > 0.0001) { r = smAll[base + i] / envAll[base + i]; if (r < lmin) { lmin = r; lidx = i; } } }
        trackX[t] = lidx; trackRel[t] = lmin;
        cx = lidx;
    }
    cx = gidx;
    for (t = bestI + 1; t < nW; t++) {
        lo = maxOf(0, cx - searchRadiusPx); hi = minOf(w - 1, cx + searchRadiusPx);
        base = t * w;
        lmin = 999; lidx = lo;
        for (i = lo; i <= hi; i++) { if (envAll[base + i] > 0.0001) { r = smAll[base + i] / envAll[base + i]; if (r < lmin) { lmin = r; lidx = i; } } }
        trackX[t] = lidx; trackRel[t] = lmin;
        cx = lidx;
    }

    blArr = newArray(nW); bhArr = newArray(nW); clArr = newArray(nW);
    rawLen = newArray(nW);
    for (t = 0; t < nW; t++) {
        closed = 0; if (trackRel[t] > relCut) closed = 1;
        clArr[t] = closed;
        rawLen[t] = -1;
        if (closed == 1) {
            blArr[t] = -1; bhArr[t] = -1;
            for (yy = y0arr[t]; yy <= y1arr[t]; yy++) closedRow[yy] = 1;
            print("     [window " + t + "] y=[" + y0arr[t] + "," + y1arr[t] + "] x_tracked=" + trackX[t] + " rel=" + d2s(trackRel[t], 3) + " > " + relCut + " -> CLOSED");
            continue;
        }
        base = t * w;
        // v5.15: UNCAPPED first - the whole point of the median computed
        // just below is to know THIS image's own typical width before
        // deciding what counts as an outlier. A fixed pixel cap here
        // (v5.14's approach) worked for the ~150-450px wounds at T12 but
        // sliced a T00 wound (500-900px, the scratch barely healed at all)
        // clean in half.
        a = trackX[t]; b = trackX[t];
        while (a > 0) { e = envAll[base + a - 1]; if (e > 0.0001 && (smAll[base + a - 1] / e) < 0.45) a--; else break; }
        while (b < w - 1) { e = envAll[base + b + 1]; if (e > 0.0001 && (smAll[base + b + 1] / e) < 0.45) b++; else break; }
        rawLen[t] = b - a + 1;
        blArr[t] = a; bhArr[t] = b;   // temporarily store the raw [a,b] run; margin applied after capping below
    }

    // Median run length among OPEN windows -> this image's own typical
    // wound width, whatever scale it happens to be at (T00 freshly-scratched
    // and wide, or T12 mostly-healed and narrow). A window whose run is a
    // big outlier relative to THAT (an open-ended histogram tail rather than
    // a real second edge - see the original v5.14 note) gets clipped back
    // to a multiple of the median instead of a fixed pixel count, so the
    // same cap logic self-scales instead of only working at one wound size.
    lens = newArray(0);
    for (t = 0; t < nW; t++) if (rawLen[t] > 0) lens = Array.concat(lens, rawLen[t]);
    medLen = 300;   // sane fallback if too few open windows to get a median
    if (lens.length >= 3) {
        Array.sort(lens);
        medLen = lens[floor(lens.length / 2)];
    }
    capHalfWidth = maxOf(150, 1.5 * medLen);
    // v5.24: absolute backstop on top of the adaptive cap. The adaptive
    // median only protects against a MINORITY of windows going haywire -
    // measured on a T24 well (0001/0002, ~95%+ healed): EVERY window's run-
    // extension failed to find a real second edge (rel_min hovers just under
    // 0.45 diffusely across nearly the whole frame at that stage, not
    // because of wound - just weaker/noisier overall contrast), so they were
    // ALL near-full-frame outliers (~1500-1650px of a 1936px-wide image) and
    // the "median of the outliers" was itself an outlier - nothing left to
    // cap against. The known-good T00 wounds on this dataset topped out
    // around ~750px average width; 600px half-width (1200px total) sits
    // comfortably above that with margin while still well below the
    // pathological near-full-frame case.
    capHalfWidth = minOf(capHalfWidth, 600);

    for (t = 0; t < nW; t++) {
        if (clArr[t] == 1) continue;
        a = blArr[t]; b = bhArr[t];   // the raw [a,b] stashed above
        if (b - a + 1 > 2 * capHalfWidth) {
            aMin = maxOf(0, trackX[t] - round(capHalfWidth));
            bMax = minOf(w - 1, trackX[t] + round(capHalfWidth));
            if (a < aMin) a = aMin;
            if (b > bMax) b = bMax;
        }
        bestLen = b - a + 1;
        mg = (marginPct / 100.0) * bestLen;
        blo = maxOf(0, round(a - mg)); bhi = minOf(w - 1, round(b + mg));
        blArr[t] = blo; bhArr[t] = bhi;
    }

    // v5.13: the tracked CENTRE is robust (that's the whole point of the
    // continuity constraint), but each window's WIDTH still comes from a
    // local, independent run-below-baseline test on just that one window -
    // measured swings of ~80px to ~830px between neighbouring windows,
    // noisy enough to destabilise everything downstream (confidence for
    // 0004 dropped to 16 before this smoothing was added). Smooth the band
    // edges over nearby OPEN windows, same reasoning and method as the old
    // per-tile smoothing in computeBandPerTile.
    smBl = newArray(nW); smBh = newArray(nW);
    smoothRadiusWin = 3;
    for (t = 0; t < nW; t++) {
        if (clArr[t] == 1) { smBl[t] = -1; smBh[t] = -1; continue; }
        sumLo = 0; sumHi = 0; cnt = 0;
        for (d = -smoothRadiusWin; d <= smoothRadiusWin; d++) {
            tt = t + d;
            if (tt < 0 || tt >= nW) continue;
            if (clArr[tt] == 1) continue;
            if (blArr[tt] < 0 || bhArr[tt] <= blArr[tt]) continue;
            sumLo += blArr[tt]; sumHi += bhArr[tt]; cnt++;
        }
        if (cnt == 0) { smBl[t] = blArr[t]; smBh[t] = bhArr[t]; continue; }
        smBl[t] = round(sumLo / cnt); smBh[t] = round(sumHi / cnt);
        print("     [window " + t + "] raw band=[" + blArr[t] + "," + bhArr[t] + "] smoothed=[" + smBl[t] + "," + smBh[t] + "]");
    }

    nTilesUsed = nW;
    tileY0 = y0arr; tileY1 = y1arr;
    tileBandLo = smBl; tileBandHi = smBh; tileClosed = clArr;
}

function computeBandPerTile(w, h, axis, marginPct, relCut, tileHeightPx) {
    // v5.6: band-per-tile. computeBand() (below, kept as fallback) derives
    // ONE band from the FULL-HEIGHT profile, which assumes the wound sits at
    // the same x for every row. It doesn't have to: the scratch can drift or
    // curve (repairWidthProfile's median edge model already assumes that),
    // and it can be closed at one end while still open at the other - a
    // single global band is then a compromise that fits no row well and, on
    // the closed end, has nothing to anchor on so it can pick up the wrong
    // minimum entirely.
    //
    // Fix: split the height into ~tileHeightPx-row chunks and repeat the
    // SAME profile-based band derivation independently on EACH chunk. Each
    // chunk also gets its own closed/open call: rel_min > relCut means that
    // chunk's own profile never dips below its own local baseline, i.e. no
    // wound in those rows - same test as hasWound(), just local instead of
    // whole-image. Closed tiles get no band at all and buildProbabilityMask()
    // leaves them as cells; open tiles are thresholded independently.
    nTilesUsed = 0;
    tileY0 = newArray(0); tileY1 = newArray(0);
    tileBandLo = newArray(0); tileBandHi = newArray(0); tileClosed = newArray(0);
    tileY0Pad = newArray(0); tileY1Pad = newArray(0);
    tileCoreLo = newArray(0); tileCoreHi = newArray(0);
    closedRow = newArray(h);                     // v5.10: rebuilt here directly from
    for (yy0 = 0; yy0 < h; yy0++) closedRow[yy0] = 0;   // the same band tiles, both rel_min- and width-closed
    if (axis != "Vertical") return;
    if (!isOpen("texQC")) return;
    if (tileHeightPx < 20) tileHeightPx = 20;

    nT = round(h / tileHeightPx);
    if (nT < 1) nT = 1;
    tH = h / nT;
    // v5.7: context padding. tileHeightPx (~200 rows) is far noisier than the
    // full-height profile (~1460 rows) the sigma=15/450/60 smoothing was
    // tuned for - noisy enough that a whole tile could land on the wrong side
    // of the closed/open call, or get a band that misses the wound entirely,
    // which then either (a) shows up as a near-straight repaired stretch
    // where repairWidthProfile has nothing valid to follow for the whole
    // tile, or (b) leaves a genuinely closed tile mis-called open, so noise
    // inside it gets thresholded and counted as wound. Padding each tile's
    // PROFILE (not where results get applied - that stays the tile's own
    // rows) with rows borrowed from its neighbours gives the smoothing steps
    // more signal without losing per-tile locality.
    padPx = tileHeightPx;

    y0arr = newArray(nT); y1arr = newArray(nT);
    y0pArr = newArray(nT); y1pArr = newArray(nT);
    blArr = newArray(nT); bhArr = newArray(nT); clArr = newArray(nT);
    coreLoArr = newArray(nT); coreHiArr = newArray(nT);
    coreLenArr = newArray(nT);
    for (t = 0; t < nT; t++) coreLenArr[t] = -1;
    for (t = 0; t < nT; t++) coreLoArr[t] = -1;
    for (t = 0; t < nT; t++) coreHiArr[t] = -1;

    for (t = 0; t < nT; t++) {
        y0 = round(t * tH);
        y1 = round((t + 1) * tH) - 1;
        if (t == nT - 1) y1 = h - 1;
        if (y1 < y0) y1 = y0;
        y0arr[t] = y0; y1arr[t] = y1;
        y0p = maxOf(0, y0 - padPx);
        y1p = minOf(h - 1, y1 + padPx);
        y0pArr[t] = y0p; y1pArr[t] = y1p;

        selectWindow("texQC");
        run("Select None");
        makeRectangle(0, y0p, w, y1p - y0p + 1);
        prof = getProfile();
        run("Select None");
        n = lengthOf(prof);
        if (n < 64) { blArr[t] = -1; bhArr[t] = -1; clArr[t] = 0; continue; }

        newImage("__cbt", "32-bit black", n, 1, 1);
        for (i = 0; i < n; i++) setPixel(i, 0, prof[i]);
        run("Gaussian Blur...", "sigma=15");
        sm = newArray(n);
        for (i = 0; i < n; i++) sm[i] = getPixel(i, 0);
        run("Maximum...", "radius=450");     // upper envelope = local cell baseline
        run("Gaussian Blur...", "sigma=60");
        env = newArray(n);
        for (i = 0; i < n; i++) env[i] = getPixel(i, 0);
        close();

        minRel = 999;
        for (i = 0; i < n; i++) { if (env[i] > 0.0001) { rr = sm[i] / env[i]; if (rr < minRel) minRel = rr; } }
        closed = 0; if (minRel > relCut) closed = 1;
        clArr[t] = closed;

        if (closed == 1) {
            blArr[t] = -1; bhArr[t] = -1;
            for (yy = y0; yy <= y1; yy++) closedRow[yy] = 1;
            print("     [tile " + t + "] y=[" + y0 + "," + y1 + "] (profile with context y=[" + y0p + "," + y1p + "]) rel_min=" + d2s(minRel, 3) + " > " + relCut + " -> CLOSED");
            continue;
        }

        // wound columns = clearly below their own local baseline (same 0.45
        // constant computeBand() uses for this internal run-detection step -
        // NOT the same thing as relCut/noWoundRel above, which decides
        // closed/open; this one shapes the band once we know it's open).
        bestLen = 0; bestA = -1; bestB = -1; runA = -1;
        for (i = 0; i < n; i++) {
            below = 0;
            if (env[i] > 0.0001) { if (sm[i] / env[i] < 0.45) below = 1; }
            if (below == 1 && runA < 0) runA = i;
            if ((below == 0 || i == n - 1) && runA >= 0) {
                runB = i - 1;
                if (below == 1 && i == n - 1) runB = i;
                if (runB - runA + 1 > bestLen) { bestLen = runB - runA + 1; bestA = runA; bestB = runB; }
                runA = -1;
            }
        }
        if (bestLen < 10) {
            blArr[t] = -1; bhArr[t] = -1;
            print("     [tile " + t + "] y=[" + y0 + "," + y1 + "] rel_min=" + d2s(minRel, 3) + " no clear minimum -> band disabled");
            continue;
        }
        mg = (marginPct / 100.0) * bestLen;
        blo = maxOf(0, round(bestA - mg));
        bhi = minOf(n - 1, round(bestB + mg));
        if (bhi - blo < 20) { blo = -1; bhi = -1; }
        blArr[t] = blo; bhArr[t] = bhi;
        coreLoArr[t] = bestA; coreHiArr[t] = bestB;
        coreLenArr[t] = bestLen;
        print("     [tile " + t + "] y=[" + y0 + "," + y1 + "] rel_min=" + d2s(minRel, 3) + " wound x=[" + bestA + "," + bestB + "] -> band=[" + blo + "," + bhi + "]");
        continue;
    }

    // v5.10: WIDTH-based closure, per tile, on top of the texture-ratio
    // (rel_min) test above. Measured on 0004: a tile that visibly narrows
    // to near-closure (core width ~100px against ~200-300px on the open
    // tiles of the SAME image) never crosses rel_min>noWoundRel - the ratio
    // test asks "is there ANY dip below baseline", and a narrowed-but-not-
    // gone wound still produces one, just a smaller one. It doesn't ask "is
    // this tile narrow", so it can't catch a local pinch/closure. This is
    // also why repairWidthProfile kept re-widening that spot: its own
    // narrow-row filter compares against the GLOBAL median width, which is
    // itself pulled up by the wide-open tiles - so a genuinely-narrowing
    // tile never looks narrow enough relative to that median either.
    // Fix: compare each tile's own core width against the WIDEST tile in
    // THIS image (not a global/median figure that the same problem could
    // contaminate) - a tile that's proportionally much narrower than the
    // clearest open tile is closing, independent of what the texture-ratio
    // test says.
    maxCoreLen = 0;
    for (t = 0; t < nT; t++) if (clArr[t] == 0 && coreLenArr[t] > maxCoreLen) maxCoreLen = coreLenArr[t];
    // DESACTIVADO por ahora: closing a tile this way is correct at the band
    // stage (verified: curvedBandMask paints the expected ~577k px), but it
    // triggers a bug further down the pipeline - the post-threshold speckle
    // cleanup (Minimum/Maximum radius=1) then eats ~73% of the OTHERWISE
    // VALID wound area on the remaining open tiles (measured on 0004: wound
    // pixel count 299323 -> 79483 right after that one step). CONFIRMED
    // (v5.11) this is independent of repairWidthProfile/smoothEdgesIndepen-
    // dent: the collapse happens at the speckle-cleanup stage, BEFORE either
    // repair function ever runs, so replacing the repair step did not fix
    // it and won't. Root cause not yet isolated - suspect the per-row
    // rectangle painting of the curved band leaves the thresholded wound
    // fragmented into thin strips rather than one solid blob when a large
    // closed stretch changes the strip's shape, and speckRadius=1 opening
    // then deletes those strips outright. Needs work directly on that
    // interaction (or on gapRadius/speckRadius near a closed-tile boundary)
    // before it's safe to turn on. The tile-level width measurement,
    // closedRow[] propagation, and the repair/confidence exemptions for
    // closedRow are all still active and harmless when this is off
    // (closedRow stays all-zero from rel_min closures only).
    widthClosureEnabled = false;
    if (maxCoreLen > 0 && widthClosureEnabled) {
        widthCloseFrac = 0.40;
        for (t = 0; t < nT; t++) {
            if (clArr[t] == 1) continue;               // already closed by rel_min
            if (coreLenArr[t] < 0) continue;            // no band at all - leave as-is
            if (coreLenArr[t] < widthCloseFrac * maxCoreLen) {
                print("     [tile " + t + "] width=" + coreLenArr[t] + "px vs widest tile=" + maxCoreLen + "px (" + d2s(100.0*coreLenArr[t]/maxCoreLen,0) + "%) < " + d2s(widthCloseFrac*100,0) + "% -> CLOSED by width");
                clArr[t] = 1; blArr[t] = -1; bhArr[t] = -1;
                // Mark these rows in closedRow[] too (already initialised
                // and partly filled earlier in this same function) so
                // buildCurvedBandMask() - which reads closedRow[], not
                // clArr[]/tileClosed[] directly - honours a width-based
                // closure exactly like a rel_min-based one.
                for (yy = y0arr[t]; yy <= y1arr[t]; yy++) closedRow[yy] = 1;
            }
        }
    }

    nTilesUsed = nT;
    tileY0 = y0arr; tileY1 = y1arr;
    tileY0Pad = y0pArr; tileY1Pad = y1pArr;
    tileCoreLo = coreLoArr; tileCoreHi = coreHiArr;

    // Smooth the band edges across neighbouring OPEN tiles (3-tap moving
    // average: self + immediate neighbours, skipping closed tiles). Each
    // tile's raw band is derived from a noisier profile than the old
    // whole-image one (a fraction of the rows), so a real, gradual drift in
    // wound position comes out as a slightly-too-wide-or-narrow band on any
    // one tile - and a hard cut from one tile's raw band to the next raw band
    // is exactly what produces a step in detected width at the seam, which is
    // what calculateConfidence's cvW term punishes. Smoothing the band EDGES
    // (not the underlying profile) keeps each tile's own local minimum as the
    // anchor while letting the boundary move gradually between tiles instead
    // of jumping.
    smBl = newArray(nT); smBh = newArray(nT);
    for (t = 0; t < nT; t++) {
        if (clArr[t] == 1) { smBl[t] = -1; smBh[t] = -1; continue; }
        sumLo = 0; sumHi = 0; cnt = 0;
        for (d = -1; d <= 1; d++) {
            tt = t + d;
            if (tt < 0 || tt >= nT) continue;
            if (clArr[tt] == 1) continue;
            if (blArr[tt] < 0 || bhArr[tt] <= blArr[tt]) continue;
            sumLo += blArr[tt]; sumHi += bhArr[tt]; cnt++;
        }
        if (cnt == 0) { smBl[t] = blArr[t]; smBh[t] = bhArr[t]; continue; }
        smBl[t] = round(sumLo / cnt); smBh[t] = round(sumHi / cnt);
    }
    tileBandLo = smBl; tileBandHi = smBh; tileClosed = clArr;
}

function computeBand(target, w, h, axis, marginPct) {
    // Derive the sub-analysis band from the 1-D TEXTURE PROFILE, not from the
    // coarse mask.
    //
    // Why: the coarse mask is exactly the thing that is wrong on a bad frame, so
    // a band built from it inherits the error. On 0002_T12 the coarse mask was
    // ~2x too wide, so the band spanned x=[450,1866] and swallowed the strong
    // cell bank on the left (texture 16-17) as well as the weak one on the right
    // (9-12) and the wound (~5). Otsu then split between the STRONG cells and
    // everything else -> threshold 12.97 -> the weak cells were called wound.
    // Anchoring the band on the profile's own minimum instead drops that
    // threshold to 10.81, i.e. above the wound and below the weak cells.
    //
    // Measured (area, width CV) vs an independent 1-D estimate:
    //          ref     band-from-mask     band-from-profile
    //   0001  12.9%   13.96% CV0.38      13.16% CV0.29
    //   0002   8.4%    9.82% CV0.50       4.14% CV0.32
    //   0003   6.6%   14.08% CV0.64       9.26% CV0.30
    //   0004  13.4%   11.89% CV0.43      11.17% CV0.34
    bandLo = -1; bandHi = -1;
    if (axis != "Vertical") return;
    if (!isOpen("texQC")) return;
    selectWindow("texQC");
    run("Select None");
    makeRectangle(0, 0, w, h);
    prof = getProfile();
    run("Select None");
    n = lengthOf(prof);
    if (n < 64) return;

    newImage("__cb", "32-bit black", n, 1, 1);
    for (i = 0; i < n; i++) setPixel(i, 0, prof[i]);
    run("Gaussian Blur...", "sigma=15");
    sm = newArray(n);
    for (i = 0; i < n; i++) sm[i] = getPixel(i, 0);
    run("Maximum...", "radius=450");     // upper envelope = local cell baseline
    run("Gaussian Blur...", "sigma=60");
    env = newArray(n);
    for (i = 0; i < n; i++) env[i] = getPixel(i, 0);
    close();

    // wound columns = clearly below their own local baseline
    bestLen = 0; bestA = -1; bestB = -1;
    runA = -1;
    for (i = 0; i < n; i++) {
        below = 0;
        if (env[i] > 0.0001) { if (sm[i] / env[i] < 0.45) below = 1; }
        if (below == 1 && runA < 0) runA = i;
        if ((below == 0 || i == n - 1) && runA >= 0) {
            runB = i - 1;
            if (below == 1 && i == n - 1) runB = i;
            if (runB - runA + 1 > bestLen) { bestLen = runB - runA + 1; bestA = runA; bestB = runB; }
            runA = -1;
        }
    }
    if (bestLen < 10) { print("     [band] no clear minimum in the profile -> band disabled"); return; }
    mg = (marginPct / 100.0) * bestLen;
    bandLo = maxOf(0, round(bestA - mg));
    bandHi = minOf(n - 1, round(bestB + mg));
    if (bandHi - bandLo < 20) { bandLo = -1; bandHi = -1; }
    print("     [band] profile: wound x=[" + bestA + "," + bestB + "] width=" + bestLen + " -> band=[" + bandLo + "," + bandHi + "]");
}


// v5.8: single global threshold (like the original v5.5 band), but the band
// itself follows a smooth curve across y instead of being one fixed
// rectangle. Uses the SAME per-tile detection as computeBandPerTile (tile
// centers, closed/open, smoothed band edges) but instead of one independent
// Otsu threshold per tile, it builds ONE curved selection spanning the whole
// height and computes ONE threshold from it - all the rows' pixels pool into
// a single histogram, same as v5.5's robustness, but the strip they come
// from bends to follow the tile centers instead of staying a fixed
// rectangle. This sidesteps the seam/threshold-mismatch problems tile-by-
// tile independent thresholding kept running into.
function buildCurvedBandMask() {
    w = getWidth(); h = getHeight();
    newImage("mask", "8-bit white", w, h, 1);
    if (nTilesUsed <= 0) return false;

    // per-tile centre row and band centre/half-width, OPEN tiles only
    cy = newArray(nTilesUsed); cbLo = newArray(nTilesUsed); cbHi = newArray(nTilesUsed);
    nOpen = 0;
    for (t = 0; t < nTilesUsed; t++) {
        if (tileClosed[t]) continue;
        if (tileBandLo[t] < 0 || tileBandHi[t] <= tileBandLo[t]) continue;
        cy[nOpen] = (tileY0[t] + tileY1[t]) / 2.0;
        cbLo[nOpen] = tileBandLo[t]; cbHi[nOpen] = tileBandHi[t];
        nOpen++;
    }
    if (nOpen == 0) return true;   // every tile closed -> mask stays all-cells

    // Build the curved strip: for every row, linearly interpolate the band
    // edges between the two nearest OPEN tile centres. Rows that fall inside
    // a CLOSED tile's own y-range get no band at all (stay cells).
    //
    // v5.12: past the FIRST/LAST open tile centre there is no second anchor
    // to interpolate toward, so this used to just hold the outermost tile's
    // band flat all the way to the frame edge. If the wound genuinely thins
    // out or ends before the edge (very plausible right at y=0 or y=h-1,
    // where there's no neighbouring tile to catch a mismatch), that flat
    // hold paints a same-width band straight through a region that may not
    // have any real wound - which is exactly the "cells at the far edge
    // detected as wound" failure mode. Taper the width to zero over one
    // tile's height beyond the outermost centre instead: at the anchor
    // itself the band is unchanged, one tile-height further out it's gone
    // to nothing. A real wound that keeps going right to the edge is barely
    // affected (its own tile still anchors close to the edge); a wound that
    // was already closing is no longer force-held open past where the data
    // actually supported it.
    newImage("curvedBandMask", "8-bit black", w, h, 1);
    setColor(255);
    taperDist = tileTargetHeightPx;
    for (y = 0; y < h; y++) {
        // v5.10: closedRow[] is built directly by computeBandPerTile() from
        // the SAME band tiles (rel_min closure + width closure), so a tile
        // closed for either reason correctly paints no band here. Plain
        // array lookup - O(1) per row instead of scanning every tile.
        if (closedRow[y] == 1) continue;

        taper = 1.0;
        if (nOpen == 1) {
            lo = cbLo[0]; hi = cbHi[0];
            dist = abs(y - cy[0]);
            taper = 1.0 - minOf(1.0, dist / taperDist);
        }
        else {
            if (y <= cy[0]) {
                lo = cbLo[0]; hi = cbHi[0];
                dist = cy[0] - y;
                taper = 1.0 - minOf(1.0, dist / taperDist);
            } else if (y >= cy[nOpen - 1]) {
                lo = cbLo[nOpen - 1]; hi = cbHi[nOpen - 1];
                dist = y - cy[nOpen - 1];
                taper = 1.0 - minOf(1.0, dist / taperDist);
            } else {
                k = 0;
                for (i = 0; i < nOpen - 1; i++) if (y >= cy[i] && y <= cy[i + 1]) { k = i; i = nOpen; }
                frac = (y - cy[k]) / (cy[k + 1] - cy[k]);
                lo = cbLo[k] + frac * (cbLo[k + 1] - cbLo[k]);
                hi = cbHi[k] + frac * (cbHi[k + 1] - cbHi[k]);
            }
        }
        if (taper < 1.0) {
            cx = (lo + hi) / 2.0;
            halfw = (hi - lo) / 2.0 * taper;
            lo = cx - halfw; hi = cx + halfw;
        }
        lo = round(lo); hi = round(hi);
        if (lo < 0) lo = 0; if (hi > w - 1) hi = w - 1;
        if (hi <= lo) continue;
        makeRectangle(lo, y, hi - lo + 1, 1);
        fill();
    }
    run("Select None");

    // One global Otsu threshold from ALL the pixels inside the curved strip.
    setThreshold(255, 255);
    run("Create Selection");
    selectWindow("probability");
    run("Restore Selection");
    setAutoThreshold(threshMethod + " dark");
    getThreshold(tLo, tHi);
    run("Select None");
    print("     [curve] global threshold (curved band) = " + tLo);

    selectWindow("probability");
    setThreshold(tLo, tHi);
    run("Convert to Mask");
    rename("__curveThr");
    // force everything OUTSIDE the curved strip back to cells
    selectWindow("curvedBandMask");
    setThreshold(255, 255);
    run("Create Selection");
    selectWindow("__curveThr");
    run("Restore Selection");
    run("Make Inverse");
    setColor(255); fill();
    run("Select None");

    closeIfOpen("mask");
    selectWindow("__curveThr"); rename("mask");
    closeIfOpen("curvedBandMask");
    return true;
}

function buildProbabilityMask() {
    totalWeight = 0;
    if (useTexture)   totalWeight += weightTexture;
    if (useIntensity) totalWeight += weightIntensity;
    if (useEntropy)   totalWeight += weightEntropy;
    if (useEdges)     totalWeight += weightEdges;
    if (totalWeight == 0) { useTexture = true; totalWeight = 1; weightTexture = 1; }

    if (useTexture && isOpen("texture")) {
        normalizeFeature("texture", "__pn"); selectWindow("__pn"); rename("__ps");
        addWeighted("__ps", weightTexture / totalWeight);
    }
    if (useIntensity && isOpen("intensity")) {
        normalizeFeature("intensity", "__pn"); selectWindow("__pn"); run("Invert"); rename("__ps");
        addWeighted("__ps", weightIntensity / totalWeight);
    }
    if (useEntropy && isOpen("entropy")) {
        normalizeFeature("entropy", "__pn"); selectWindow("__pn"); rename("__ps");
        addWeighted("__ps", weightEntropy / totalWeight);
    }
    if (useEdges && isOpen("edge")) {
        normalizeFeature("edge", "__pn"); selectWindow("__pn"); rename("__ps");
        addWeighted("__ps", weightEdges / totalWeight);
    }
    if (!isOpen("probability")) {
        // fallback: use raw corrected intensity if somehow nothing built
        selectWindow("corrected"); run("Duplicate...", "title=probability"); run("32-bit");
    }

    selectWindow("probability");
    resetMinAndMax(); run("8-bit");
    // Keep a snapshot for the optional QC export before this window is
    // consumed by Convert to Mask.
    if (saveQC) { run("Duplicate...", "title=probQC"); selectWindow("probability"); }
    // Threshold method is user-selectable. Otsu is the classic default but it
    // drifts when one class dominates (e.g. a mostly-healed wound at late
    // timepoints, where "cell" pixels vastly outnumber "wound" pixels).
    // Triangle and Huang cope better with that imbalance because they don't
    // assume two comparably-sized populations - worth trying on late-timepoint
    // images if Otsu under-segments the wound.
    if (useBand && nTilesUsed > 0) {
        buildCurvedBandMask();
    } else if (useBand && bandLo >= 0 && bandHi > bandLo) {
        // Fallback: old single global band (kept for pass 1 / non-tiled use).
        // ImageJ computes the auto-threshold from the CURRENT SELECTION's
        // histogram, so selecting the band is all it takes to exclude the
        // far-side cell population from the threshold decision.
        makeRectangle(bandLo, 0, bandHi - bandLo + 1, getHeight());
        setAutoThreshold(threshMethod + " dark");
        getThreshold(tLo, tHi);
        print("     [band] threshold inside the band = " + tLo + " (band x=[" + bandLo + "," + bandHi + "])");
        run("Select None");
        setThreshold(tLo, tHi);
        run("Convert to Mask");
        rename("mask");
        // Outside the band there is, by construction, no wound: force it to
        // cells so nothing out there can survive as a false wound.
        makeRectangle(bandLo, 0, bandHi - bandLo + 1, getHeight());
        run("Make Inverse");
        setColor(255); fill();
        run("Select None");
        setColor(255);
    } else {
        setAutoThreshold(threshMethod + " dark");
        run("Convert to Mask");
        rename("mask");
    }
    closeIfOpen("probability");
    return true;
}

// Blend one already-signed feature score (high = cell) into "probability" by
// weighted sum. If probability doesn't exist yet, this score seeds it.
function addWeighted(scoreName, w) {
    if (!isOpen(scoreName)) return;
    selectWindow(scoreName); run("32-bit"); if (w < 1) run("Multiply...", "value=" + w);
    if (!isOpen("probability")) { rename("probability"); return; }
    imageCalculator("Add create 32-bit", "probability", scoreName);
    closeIfOpen("probability"); closeIfOpen(scoreName);
    selectWindow("Result of probability"); rename("probability");
}

// Divide the texture map by its own smooth per-column UPPER ENVELOPE, so the
// threshold is judged against the LOCAL cell-texture baseline instead of one
// global number.
//
// Why this and not a shading correction: measured on the real 12h frames, the
// cells on one side of the field carry texture 13-16 and the cells on the other
// side only 7-10 - a ~2x optical drift across the frame. Global Otsu lands at
// ~12.4, i.e. BETWEEN the two banks, so the entire weaker half drops below the
// threshold and is reported as wound (that is the 64-72% over-detection). The
// wound itself is still an unmistakable LOCAL minimum (texture ~2) in every
// frame - it just isn't the lowest thing globally any more.
//
// The envelope is a running MAXIMUM across the scratch, wide enough to reach
// over the wound and land on the cell banks either side, then smoothed. So
// inside the wound the baseline is the neighbouring cells' texture (ratio near
// 0), while on the banks the ratio is near 1 - wherever they sit in absolute
// terms. Validated on the 1-D profile: wound width 689 px on the clean T00
// control (true wound 543-1370) and 128-259 px on the four 12h frames, one
// contiguous region each, i.e. a wound that CLOSES over time as it must.
//
// All heavy lifting is done by native ImageJ filters on a 1-row image, not by
// macro loops, which would be far too slow over hundreds of frames.
function normalizeTextureEnvelope(texName, w, h, axis) {
    if (!isOpen(texName)) return;
    if (axis != "Vertical") return;   // column profile only applies to a vertical scratch
    selectWindow(texName);
    run("Select None");
    makeRectangle(0, 0, w, h);
    prof = getProfile();              // rectangular selection -> column averages
    run("Select None");
    n = lengthOf(prof);
    if (n < 32) return;

    newImage("__prof", "32-bit black", n, 1, 1);
    for (i = 0; i < n; i++) setPixel(i, 0, prof[i]);
    run("Gaussian Blur...", "sigma=15");          // de-noise the profile
    run("Maximum...", "radius=450");              // upper envelope: reach across the wound
    run("Gaussian Blur...", "sigma=60");          // smooth the baseline
    run("Add...", "value=0.0001");                // never divide by zero
    run("Size...", "width=" + n + " height=" + h + " depth=1 interpolation=None");
    rename("__env");

    imageCalculator("Divide create 32-bit", texName, "__env");
    closeIfOpen("__env");
    closeIfOpen(texName);
    selectWindow("Result of " + texName);
    rename(texName);
}

function normalizeFeature(source, target) {
    if (!isOpen(source)) return;
    selectWindow(source); run("Duplicate...", "title=" + target); resetMinAndMax(); run("32-bit");
    getStatistics(area, mean, min, max, std); if (std == 0) std = 1;
    run("Subtract...", "value=" + mean); run("Divide...", "value=" + std); resetMinAndMax(); run("8-bit");
}

// ============================================================================
// GEOMETRY & FILTERING
// ============================================================================

// Robust scratch-axis detection.
//
// The OLD rule took the bounding box of ALL foreground and called the axis
// vertical only if that box was taller than wide. On a landscape frame (yours
// are 1936x1460) a single stray pixel near opposite edges blows the box up to
// nearly the full frame, and since 1460 is not > 1936 it then answered
// "Horizontal" - for essentially any image with a speck of debris. A flipped
// axis mis-orients BOTH the central band and the bay filling, producing big
// rectangular artefacts, and explains why only images with a perfectly clean
// mask came out right. Verified on the real data: adding just 4 corner pixels
// to a known-good vertical mask flips the old rule (bbox 849x1008 ->
// 1927x1451).
//
// FIX: measure the bounding box of the LARGEST PARTICLE only. Stray specks are
// separate small particles, so they can never stretch the box. This keeps the
// simple, predictable "taller than wide => vertical" test and needs no
// setKeyDown()/profile tricks (setKeyDown leaves a global keyboard state that
// can leak into later commands).
function detectAxisFromMask(maskName, w, h) {
    if (!isOpen(maskName)) return "Vertical";
    selectWindow(maskName);
    run("Select None");
    roiManager("reset");
    run("Analyze Particles...", "size=0-Infinity pixel add");
    n = roiManager("count");
    if (n == 0) { roiManager("reset"); run("Select None"); return "Vertical"; }
    maxArea = -1; maxROI = 0;
    for (i = 0; i < n; i++) {
        roiManager("select", i);
        getStatistics(aArea);
        if (aArea > maxArea) { maxArea = aArea; maxROI = i; }
    }
    roiManager("select", maxROI);
    getSelectionBounds(bx, by, bw, bh);
    roiManager("reset");
    run("Select None");
    if (bh > bw) return "Vertical";
    return "Horizontal";
}

function removeGeometricDebris(target, axis) {
    // Shape filter for leftover debris.
    //
    // BUG FIXED (found by actually running the macro headless): the old bounds
    // were 0.2 <= bw/bh <= 5 regardless of orientation. But a VERTICAL scratch
    // is by definition tall and narrow, and it gets narrower as it heals - at
    // 12 h it is ~200 px wide over a 1460 px frame, i.e. aspect 0.137, which is
    // BELOW 0.2. So this function deleted the correct, healed wound outright:
    //   [dbg] tras modelo de bordes: 255=196347   (6.9% - correct, ref 8.4%)
    //   [dbg] tras rechazo debris:   255=0        (all gone)
    // Meanwhile a BAD, over-wide mask (aspect 0.41) sailed through - so the
    // filter was actively selecting for the wrong answer.
    //
    // Correct rule: along the scratch axis a wound may be arbitrarily narrow;
    // what it may never be is WIDER than it is long. Only that is rejected.
    //
    // It also runs after keepBestParticle(), when a single particle is left, so
    // it can only ever keep or destroy the whole wound - hence the guard below:
    // if the filter would remove everything, it is the filter that is wrong.
    if (!isOpen(target)) return 0;
    removed = 0;
    selectWindow(target); getDimensions(w, h, c, z, t);
    roiManager("reset"); run("Analyze Particles...", "size=0-Infinity pixel add"); n = roiManager("count");
    if (n == 0) return 0;

    newImage("filtered_wound", "8-bit black", w, h, 1);
    setColor(255);
    kept = 0;
    for (i = n - 1; i >= 0; i--) {
        selectWindow(target);
        roiManager("select", i); getSelectionBounds(x, y, bw, bh);
        if (axis == "Vertical") keep = (bh >= bw);      // taller than wide
        else                    keep = (bw >= bh);      // wider than tall
        if (keep) { selectWindow("filtered_wound"); roiManager("select", i); fill(); kept++; }
        else removed++;
    }
    roiManager("reset");
    run("Select None");
    if (kept == 0) {
        // Everything was rejected: trust the mask, not the filter.
        print("     (shape filter OVERRULED: it would have deleted the whole wound)");
        closeIfOpen("filtered_wound");
        return 0;
    }
    closeIfOpen(target); selectWindow("filtered_wound"); rename(target);
    return removed;
}

// Confidence from BAND GEOMETRY, not particle count.
//
// The old metric counted particles and subtracted 5 per particle above 5. But
// "Keep largest particle only" guarantees exactly ONE particle, so it always
// returned 100 - which is precisely why obviously-broken images were never
// flagged. It measured nothing.
//
// A real scratch is a band that crosses EVERY scan line, keeps a roughly
// consistent width, and does not run into the frame edge. Deviations from
// those three are what actually distinguishes a good segmentation from a
// broken one. Validated against the real outputs:
//   good image : coverage 1.00, CV 0.23, edge no  -> 100
//   bad images : coverage 0.48-1.00, CV 0.32-0.78, edge yes -> 67, 6, 0
// i.e. all three bad ones fall below the default 70 warning threshold and the
// good one passes.
// Repair scan lines where the wound is missing or anomalously narrow, by
// interpolating the wound EDGES from the nearest healthy lines.
//
// Measured motivation: in this dataset the broken outputs have only ~49-52% of
// rows containing any wound, while the neighbouring rows measure a 714-1488 px
// wide wound - and those gaps are NOT enclosed holes (fill-holes finds zero),
// so "Fill Holes" mathematically cannot recover them. A scratch has a
// physically continuous width along its length, so a line that abruptly has no
// wound while its neighbours do is a detection failure (cells bridging, debris,
// a shadow), not biology.
//
// This does NOT invent area freely: a repaired line is bounded by the edges the
// NEAREST HEALTHY LINES actually measured, interpolated between them. Lines are
// only touched if their span falls below minFracOfMedian % of the median span,
// so genuinely tapering wounds are left alone. Returns the number of lines
// repaired, which calculateConfidence() uses as direct evidence of trouble.
// LAST-RESORT edge model, for difficult frames only.
//
// Idea (yours): where the scratch outline goes wrong, replace it with what the
// GOOD part of the scratch says the outline should be. A real scratch has left
// and right edges L(y), R(y) that vary smoothly along its length, so an
// excursion that suddenly juts hundreds of pixels sideways on one line is an
// artifact, not biology - and its own neighbours already know where the edge
// belongs.
//
// Done robustly: run a wide MEDIAN along each edge profile (a median ignores
// outliers instead of being dragged by them, unlike a mean), then clip each
// line's edges to within k x MAD of that model. Clipping - not replacing - so
// the genuinely ragged cell-scale edge detail survives; only the gross
// excursions are pulled back.
//
// Measured on the real failing 12h frames: width CV 0.36/0.45/0.69 -> 0.21/0.36/0.42
// and the mask pulled back from x=[0,1935] (the entire frame) to a proper band
// (x=[748,1245] etc), while the wound AREA barely moves (17.23%->17.29%,
// 11.21%->11.07%) - the wound is kept, only the arms are cut.
//
// Applied ONLY on the re-analysis pass (difficult images), never routinely.
function smoothEdgeModel(target, w, h, axis, kMad) {
    if (!isOpen(target)) return;
    if (kMad <= 0) return;
    selectWindow(target);
    run("Select None");
    if (axis == "Vertical") { nLines = h; len = w; } else { nLines = w; len = h; }

    Lr = newArray(nLines); Rr = newArray(nLines); okr = newArray(nLines);
    nOK = 0;
    for (k = 0; k < nLines; k++) {
        if (axis == "Vertical") makeLine(0, k, len - 1, k);
        else                    makeLine(k, 0, k, len - 1);
        p = getProfile();
        np3 = lengthOf(p);
        a = -1; b = -1;
        for (i = 0; i < np3; i++) if (p[i] > 0) { a = i; i = np3; }
        if (a >= 0) { for (i = np3 - 1; i >= 0; i--) if (p[i] > 0) { b = i; i = -1; } }
        Lr[k] = a; Rr[k] = b;
        if (a >= 0) { okr[k] = 1; nOK++; } else okr[k] = 0;
    }
    run("Select None");
    if (nOK < 20) return;

    // fill gaps so the median filter sees a continuous profile
    lastA = -1; lastB = -1;
    for (k = 0; k < nLines; k++) { if (okr[k] == 1) { lastA = Lr[k]; lastB = Rr[k]; } else if (lastA >= 0) { Lr[k] = lastA; Rr[k] = lastB; } }
    for (k = nLines - 1; k >= 0; k--) { if (Lr[k] < 0 && k < nLines - 1) { Lr[k] = Lr[k+1]; Rr[k] = Rr[k+1]; } }

    Lm = median1D(Lr, 75);
    Rm = median1D(Rr, 75);
    // median wound width, to scale the tolerance to the wound itself
    wtmp = newArray(nOK); j2 = 0;
    for (k = 0; k < nLines; k++) if (okr[k] == 1) { wtmp[j2] = Rr[k] - Lr[k] + 1; j2++; }
    Array.sort(wtmp);
    medW = wtmp[floor(nOK / 2)];
    madL = mad1D(Lr, Lm, okr);
    madR = mad1D(Rr, Rm, okr);
    // Allow the edge to wander by a fraction of the wound's own WIDTH, not just
    // by k*MAD. After the repair/trim steps many lines share an identical edge,
    // so the MAD collapses towards 0; clipping at k*0 then forced every line
    // onto the median and the wound came out as a dead-straight ruler line -
    // visibly artificial and, worse, no longer following the real cell front.
    // A real scratch edge is ragged at roughly the scale of a cell, so the floor
    // is tied to the wound width instead of to a constant.
    wSum = 0; wN = 0;
    for (k = 0; k < nLines; k++) if (okr[k] == 1) { wSum += (Rr[k] - Lr[k] + 1); wN++; }
    floorDev = 8;
    if (wN > 0) floorDev = maxOf(8, 0.18 * (wSum / wN) / kMad);
    if (madL < floorDev) madL = floorDev;
    if (madR < floorDev) madR = floorDev;

    setColor(0);
    for (k = 0; k < nLines; k++) {
        if (okr[k] == 0) continue;
        loB = Lm[k] - kMad * madL;
        hiB = Rm[k] + kMad * madR;
        na = Lr[k]; nb = Rr[k];
        if (na < loB) na = loB;
        if (nb > hiB) nb = hiB;
        na = round(na); nb = round(nb);
        if (na < 0) na = 0;
        if (nb > len - 1) nb = len - 1;
        if (nb < na) continue;
        // wipe the line, then lay back only the clipped span
        setColor(0);
        if (axis == "Vertical") makeRectangle(0, k, len, 1);
        else                    makeRectangle(k, 0, 1, len);
        fill();
        setColor(255);
        if (axis == "Vertical") makeRectangle(na, k, nb - na + 1, 1);
        else                    makeRectangle(k, na, 1, nb - na + 1);
        fill();
    }
    run("Select None");
    setColor(255);
}

// 1-D running median via a native filter on a 1-row image (macro loops would be
// far too slow at ~1500 lines x hundreds of images).
function median1D(arr, radius) {
    n = lengthOf(arr);
    newImage("__m1", "32-bit black", n, 1, 1);
    for (i = 0; i < n; i++) setPixel(i, 0, arr[i]);
    run("Median...", "radius=" + radius);
    out = newArray(n);
    for (i = 0; i < n; i++) out[i] = getPixel(i, 0);
    close();
    return out;
}

// Median absolute deviation of arr from model, over valid lines only.
function mad1D(arr, model, okr) {
    n = lengthOf(arr);
    cnt = 0;
    for (i = 0; i < n; i++) if (okr[i] == 1) cnt++;
    if (cnt < 5) return 0;
    d = newArray(cnt);
    j = 0;
    for (i = 0; i < n; i++) if (okr[i] == 1) { d[j] = abs(arr[i] - model[i]); j++; }
    Array.sort(d);
    return d[floor(cnt / 2)];
}

// v5.11: replaces repairWidthProfile() as the main post-threshold cleanup.
// Detects the left/right edge of each row independently (same as before),
// then smooths EACH edge with its own small moving-median window built ONLY
// from the valid rows actually inside that window - no forward-fill across
// gaps, no global median-width gate. A row with no valid neighbours in its
// window is left empty rather than reconstructed from something rows away,
// so a genuinely closed stretch stays closed instead of getting redrawn.
function smoothEdgesIndependent(target, w, h, axis, medianRadiusRows) {
    repairedRows = 0;
    if (!isOpen(target)) return 0;
    if (medianRadiusRows <= 0) return 0;
    selectWindow(target);
    run("Select None");
    if (axis == "Vertical") { nLines = h; len = w; } else { nLines = w; len = h; }

    aArr = newArray(nLines); bArr = newArray(nLines); okArr = newArray(nLines);
    nValid = 0;
    for (k = 0; k < nLines; k++) {
        if (axis == "Vertical") makeLine(0, k, len - 1, k);
        else                    makeLine(k, 0, k, len - 1);
        p = getProfile();
        np2 = lengthOf(p);
        a = -1; b = -1;
        for (i = 0; i < np2; i++) if (p[i] > 0) { a = i; i = np2; }
        if (a >= 0) { for (i = np2 - 1; i >= 0; i--) if (p[i] > 0) { b = i; i = -1; } }
        aArr[k] = a; bArr[k] = b;
        if (a >= 0) { okArr[k] = 1; nValid++; } else okArr[k] = 0;
    }
    run("Select None");
    if (nValid < 5) return 0;

    aSm = newArray(nLines); bSm = newArray(nLines); okSm = newArray(nLines);
    for (k = 0; k < nLines; k++) {
        lo = k - medianRadiusRows; if (lo < 0) lo = 0;
        hi = k + medianRadiusRows; if (hi > nLines - 1) hi = nLines - 1;
        cnt = 0;
        for (i = lo; i <= hi; i++) if (okArr[i] == 1) cnt++;
        if (cnt == 0) { okSm[k] = 0; continue; }
        va = newArray(cnt); vb = newArray(cnt);
        j = 0;
        for (i = lo; i <= hi; i++) if (okArr[i] == 1) { va[j] = aArr[i]; vb[j] = bArr[i]; j++; }
        Array.sort(va); Array.sort(vb);
        aSm[k] = va[floor(cnt / 2)]; bSm[k] = vb[floor(cnt / 2)];
        okSm[k] = 1;
    }

    selectWindow(target);
    setColor(0);
    if (axis == "Vertical") makeRectangle(0, 0, len, nLines); else makeRectangle(0, 0, nLines, len);
    fill();
    setColor(255);
    changed = 0;
    for (k = 0; k < nLines; k++) {
        if (okSm[k] == 0) continue;
        na = round(aSm[k]); nb = round(bSm[k]);
        if (na < 0) na = 0;
        if (nb > len - 1) nb = len - 1;
        if (nb < na) continue;
        if (axis == "Vertical") makeRectangle(na, k, nb - na + 1, 1);
        else                    makeRectangle(k, na, 1, nb - na + 1);
        fill();
        // v5.16: only count a row as "repaired" (for the confidence penalty)
        // when it was genuinely invalid before (no detection at all) or the
        // median smoothing moved an edge by a SUBSTANTIAL amount - not any
        // 1-2px nudge, which the median filter applies to almost every row
        // as routine denoising, not correction of a failure. Measured: with
        // the old "any difference counts" rule, repFrac sat at 0.65-0.75 on
        // every single image regardless of how clean the result actually
        // looked, because it was really just counting "did smoothing touch
        // this row" - true on nearly all of them by construction. That
        // single term alone was costing ~40-45 confidence points uniformly.
        substantialShiftPx = 15;
        wasInvalid = (okArr[k] == 0);
        shiftedALot = false;
        if (!wasInvalid) {
            if (abs(aArr[k] - na) > substantialShiftPx || abs(bArr[k] - nb) > substantialShiftPx) shiftedALot = true;
        }
        if (wasInvalid || shiftedALot) changed++;
    }
    run("Select None");
    setColor(255);
    repairedRows = changed;
    return changed;
}

function repairWidthProfile(target, w, h, axis, minFracOfMedian, maxFracOfMedian) {
    repairedRows = 0;
    if (!isOpen(target)) return 0;
    if (minFracOfMedian <= 0 && maxFracOfMedian <= 0) return 0;
    selectWindow(target);
    run("Select None");
    if (axis == "Vertical") { nLines = h; len = w; } else { nLines = w; len = h; }

    aArr = newArray(nLines);
    bArr = newArray(nLines);
    okArr = newArray(nLines);
    spanArr = newArray(nLines);
    nValid = 0;
    for (k = 0; k < nLines; k++) {
        if (axis == "Vertical") makeLine(0, k, len - 1, k);
        else                    makeLine(k, 0, k, len - 1);
        p = getProfile();
        np2 = lengthOf(p);
        a = -1; b = -1;
        for (i = 0; i < np2; i++) if (p[i] > 0) { a = i; i = np2; }
        if (a >= 0) { for (i = np2 - 1; i >= 0; i--) if (p[i] > 0) { b = i; i = -1; } }
        aArr[k] = a; bArr[k] = b;
        if (a >= 0) { spanArr[k] = b - a + 1; okArr[k] = 1; nValid++; }
        else { spanArr[k] = 0; okArr[k] = 0; }
    }
    run("Select None");
    if (nValid < 5) return 0;

    // median span of the lines that DID find something
    tmp = newArray(nValid);
    j = 0;
    for (k = 0; k < nLines; k++) if (okArr[k] == 1) { tmp[j] = spanArr[k]; j++; }
    Array.sort(tmp);
    medSpan = tmp[floor(nValid / 2)];
    minSpan = (minFracOfMedian / 100.0) * medSpan;
    maxSpan = 1e12;
    if (maxFracOfMedian > 0) maxSpan = (maxFracOfMedian / 100.0) * medSpan;

    // Demote lines that are too NARROW (detector lost the wound there) AND
    // lines that are too WIDE. A scratch has a roughly constant width along its
    // length, so a line suddenly 2x wider than the median is a spurious lateral
    // arm, not wound. Measured on the real failing frames: trimming these takes
    // the width CV from 0.48-0.81 down to 0.29-0.38 and pulls the mask back from
    // x=[0,1935] (spanning the whole frame) to a sensible band, while the wound
    // area barely moves (20.3%->18.6%) - i.e. the band survives and only the
    // arms go. Those arms cannot be removed by particle selection because they
    // are CONNECTED to the real wound and so form one single component.
    for (k = 0; k < nLines; k++)
        if (okArr[k] == 1 && (spanArr[k] < minSpan || spanArr[k] > maxSpan)) okArr[k] = 0;

    // Robust edge model over the WHOLE profile: a wide running median follows
    // the wound's real curve and ignores the bad lines instead of being dragged
    // by them. Repairing towards THIS, rather than drawing a straight chord
    // between the two nearest healthy lines, is what stops a reconstructed
    // stretch from looking ruled: measured, a real edge only holds still for
    // ~10 lines at a time, while a chord-repaired stretch ran perfectly flat for
    // 125 lines - which is exactly the "straight bits that don't follow the
    // wound" you can see.
    aFill = newArray(nLines); bFill = newArray(nLines);
    lastA2 = -1; lastB2 = -1;
    for (k = 0; k < nLines; k++) {
        if (okArr[k] == 1) { lastA2 = aArr[k]; lastB2 = bArr[k]; }
        aFill[k] = lastA2; bFill[k] = lastB2;
    }
    for (k = nLines - 1; k >= 0; k--) {
        if (aFill[k] < 0 && k < nLines - 1) { aFill[k] = aFill[k+1]; bFill[k] = bFill[k+1]; }
    }
    aMod = median1D(aFill, 75);
    bMod = median1D(bFill, 75);

    // how much does the HEALTHY edge naturally wander line-to-line?
    edgeJitter = 0;
    dsum = 0; dn = 0; prev = -1;
    for (k = 0; k < nLines; k++) {
        if (okArr[k] == 1) {
            if (prev >= 0) { dsum = dsum + abs(aArr[k] - aArr[prev]); dn++; }
            prev = k;
        }
    }
    if (dn > 0) edgeJitter = minOf(15, round(dsum / dn));

    setColor(255);
    for (k = 0; k < nLines; k++) {
        if (okArr[k] == 1) continue;
        // v5.10: a row inside a TILE-CONFIRMED closed stretch (closedRow[])
        // is not a detection failure - it's genuinely zero-width, and this
        // loop has no way to tell "confidently empty" apart from "detector
        // lost it here" other than this flag. Without it, the forward-filled
        // edge model (aFill/bFill above) just keeps extending the last real
        // edge position across the whole closed stretch, redrawing a wound
        // where the band stage correctly found none - measured on 0004, a
        // 417-row closed stretch got filled in solid this way. Leave these
        // rows exactly as segmentation produced them (empty).
        if (axis == "Vertical" && closedRow[k] == 1) continue;
        lo = -1;
        for (i = k - 1; i >= 0; i--) if (okArr[i] == 1) { lo = i; i = -1; }
        hi = -1;
        for (i = k + 1; i < nLines; i++) if (okArr[i] == 1) { hi = i; i = nLines; }
        if (lo < 0 && hi < 0) continue;          // nothing healthy to learn from
        // Follow the median edge model - it curves with the wound.
        na = round(aMod[k]);
        nb = round(bMod[k]);
        // A straight interpolation between two healthy lines is geometrically
        // reasonable but looks obviously drawn-on: measured, a real edge only
        // ever holds still for ~10-13 lines at a time, whereas a reconstructed
        // stretch was running perfectly flat for 125. Borrow the local
        // roughness of the real edge so a repaired stretch is indistinguishable
        // in texture from the rest. This is cosmetic on purpose - the amplitude
        // is taken from the edge's own measured wander, so it adds no area bias,
        // it just stops a repair from announcing itself as a ruled line.
        if (edgeJitter > 0 && lo >= 0 && hi >= 0) {
            jit = edgeJitter;
            na = na + round((random() - 0.5) * 2 * jit);
            nb = nb + round((random() - 0.5) * 2 * jit);
        }
        if (na < 0) na = 0;
        if (nb > len - 1) nb = len - 1;
        if (nb < na) continue;
        sp = nb - na + 1;
        // Wipe the whole line first: a too-WIDE line has to lose its arms, not
        // just gain pixels. (A too-narrow line is empty here anyway.)
        setColor(0);
        if (axis == "Vertical") makeRectangle(0, k, len, 1);
        else                    makeRectangle(k, 0, 1, len);
        fill();
        setColor(255);
        if (axis == "Vertical") makeRectangle(na, k, sp, 1);
        else                    makeRectangle(k, na, 1, sp);
        fill();
        repairedRows++;
    }
    run("Select None");
    return repairedRows;
}

function calculateConfidence(target, w, h, axis) {
    if (!isOpen(target)) return 0;
    selectWindow(target);
    run("Select None");
    if (axis == "Vertical") { nLines = h; len = w; } else { nLines = w; len = h; }
    nValid = 0; sumW = 0; sumW2 = 0; touchesEdge = false;
    sumDiff2 = 0; nDiff = 0; prevW = -1;
    for (k = 0; k < nLines; k++) {
        if (axis == "Vertical") makeLine(0, k, len - 1, k);
        else                    makeLine(k, 0, k, len - 1);
        p = getProfile();
        np_ = lengthOf(p);
        a = -1;
        for (i = 0; i < np_; i++) if (p[i] > 0) { a = i; i = np_; }
        if (a < 0) { prevW = -1; continue; }
        b = -1;
        for (i = np_ - 1; i >= 0; i--) if (p[i] > 0) { b = i; i = -1; }
        wdt = b - a + 1;
        nValid++; sumW += wdt; sumW2 += wdt * wdt;
        // v5.18: roughness - how much the width jumps from ONE row to the
        // NEXT (only across immediately-consecutive valid rows; a gap, e.g.
        // a confirmed-closed stretch, doesn't count as a "jump"). A wound
        // that's legitimately wavy (wide, then gradually narrow, then wide
        // again - see 0003 T12, range 104-453px but every step smooth) has
        // small row-to-row jumps despite a big overall range; a broken
        // detection producing the same overall range via sudden discontinu-
        // ities does not. cvW (global spread) can't tell these apart -
        // roughness can.
        if (prevW >= 0) { d = wdt - prevW; sumDiff2 += d * d; nDiff++; }
        prevW = wdt;
        if (a == 0 || b == len - 1) touchesEdge = true;
    }
    run("Select None");
    if (nValid == 0) return 0;
    // v5.10: rows inside a TILE-CONFIRMED closed stretch (closedRow[]) are
    // SUPPOSED to have zero width - that's correct behaviour, not missed
    // detection, so they shouldn't count against coverage. Without this, a
    // legitimately part-closed wound (closed in the middle, open at both
    // ends - the whole point of the closed-row detection) tanks confidence
    // just for being correctly detected as partially closed.
    nRelevant = nLines;
    if (axis == "Vertical") {
        nRelevant = 0;
        for (k = 0; k < nLines; k++) if (closedRow[k] == 0) nRelevant++;
        if (nRelevant == 0) nRelevant = nLines;
    }
    coverage = nValid / nRelevant;
    meanW = sumW / nValid;
    varW = sumW2 / nValid - meanW * meanW;
    if (varW < 0) varW = 0;
    cvW = 0;
    if (meanW > 0) cvW = sqrt(varW) / meanW;
    roughness = 0;
    if (nDiff > 0 && meanW > 0) roughness = sqrt(sumDiff2 / nDiff) / meanW;

    score = 100;
    score -= (1 - coverage) * 60;            // band does not cross every line
    // v5.18: penalise ROUGHNESS (row-to-row width jumps) as the PRIMARY
    // width-shape check. A wound can legitimately be wide in one place and
    // narrow in another; measured on 0003 T12 (104-453px range, cvW=0.45,
    // previously flagged) every step between rows was small and smooth -
    // real width, not a detection problem. What SHOULD cost confidence is
    // the band jumping around erratically row to row, which is what
    // roughness actually measures.
    score -= maxOf(0, roughness - 0.08) * 220;
    // v5.19: cvW kept as a SECOND, much more lenient check - a safety net
    // for whatever roughness might miss (e.g. a real but smooth transition
    // between two very different scales, which stays low-jump per row and
    // so would slip past roughness alone). It only fires far beyond the
    // 0.44-0.47 seen on this dataset's known-good wavy frames, so it should
    // never double-penalise a genuinely smooth-but-wide-ranging wound - only
    // something roughness-blind AND far more extreme than anything already
    // confirmed healthy.
    score -= maxOf(0, cvW - 0.70) * 150;
    if (touchesEdge) score -= 25;            // runs off the frame - not a scratch
    // How much of the band had to be RECONSTRUCTED by repairWidthProfile().
    // After repair the band looks continuous, so coverage alone would now look
    // healthy - this term keeps the evidence that it did not start that way.
    repFrac = 0;
    if (nLines > 0) repFrac = repairedRows / nLines;
    score -= repFrac * 60;

    // PHYSICAL VALIDITY: is the thing we called "wound" actually cell-free?
    // Everything above only measures whether the mask is BAND-SHAPED. A mask
    // that simply swallows the whole frame is a perfectly wide, perfectly
    // continuous, perfectly uniform band and therefore scored ~95 - which is
    // exactly how a 64.7% "wound" at 12 h (bigger than the same well at 0 h,
    // which is impossible) sailed through unflagged. So compare the texture
    // INSIDE the mask with the texture OUTSIDE it: bare substrate is smooth and
    // cells are textured, so a correct wound has outside/inside >> 1 (measured
    // 4.5 on a clean frame). A ratio near 1 means we swallowed the cells too.
    texRatio = -1;
    if (isOpen("texQC")) {
        selectWindow(target);
        run("Select None");
        setThreshold(255, 255);
        run("Create Selection");
        resetThreshold();
        if (selectionType() != -1) {
            selectWindow("texQC");
            run("Restore Selection");
            getStatistics(aIn, meanIn);
            run("Make Inverse");
            getStatistics(aOut, meanOut);
            run("Select None");
            if (meanIn > 0.0001) texRatio = meanOut / meanIn;
        }
        selectWindow(target);
        run("Select None");
    }
    if (texRatio >= 0) {
        // full marks from 3x upward; nothing at 1x (inside looks like outside)
        score -= maxOf(0, minOf(60, (3 - texRatio) * 30));
    }
    if (score < 0) score = 0;
    if (score > 100) score = 100;
    return score;
}

// ============================================================================
// MORPHOLOGY HELPERS
// ============================================================================

function removeSmallIslands(minPx) {
    // NOTE: "Analyze Particles... show=Masks" names its output window
    // "Mask of <source title>", never literally "Mask" - so the previous
    // `if (isOpen("Mask")) rename("mask");` never matched and this was a
    // silent no-op that also leaked an extra window. Fix: the newly created
    // mask is simply the ACTIVE window right after the command runs, so
    // rename whatever that is instead of guessing its title.
    run("Select None");
    run("Analyze Particles...", "size=" + minPx + "-Infinity pixel show=Masks clear");
    rename("__isl");
    if (is("Inverting LUT")) run("Invert LUT");   // normalise: 255 = object
    closeIfOpen("mask");
    selectWindow("__isl");
    rename("mask");
}

// Clear everything OUTSIDE the central band, so only the strip where the
// scratch actually lives can contribute. For a VERTICAL scratch the wound
// runs top-to-bottom, so the band is a vertical strip and we restrict along
// X; for a HORIZONTAL scratch we restrict along Y. This is the real "central
// region only" behaviour - the old checkbox of that name only kept the
// largest particle, which is a different (and at late timepoints wrong)
// thing.
// Diagnostic: prints the foreground/background pixel count at each pipeline
// stage. Tick "Save QC maps" to enable it. If a run ever reports 0.00% again,
// enable it and the FIRST stage printing 255=0 is the culprit - no guesswork.
function dbgCount(stage, imgName) {
    if (!saveQC) return;
    if (!isOpen(imgName)) { print("     [dbg] " + stage + ": <" + imgName + "> does not exist"); return; }
    selectWindow(imgName);
    run("Select None");
    getHistogram(dv, dc, 256);
    print("     [dbg] " + stage + ": 255=" + dc[255] + "  0=" + dc[0] + "  invLUT=" + is("Inverting LUT"));
}

function restrictToCentralBand(target, w, h, axis, bandPct) {
    if (!isOpen(target)) return;
    selectWindow(target);
    run("Select None");
    if (axis == "Vertical") {
        bw = round(w * bandPct / 100.0);
        if (bw < 1) bw = 1;
        x0 = round((w - bw) / 2);
        makeRectangle(x0, 0, bw, h);
    } else {
        bh = round(h * bandPct / 100.0);
        if (bh < 1) bh = 1;
        y0 = round((h - bh) / 2);
        makeRectangle(0, y0, w, bh);
    }
    run("Make Inverse");
    // Use setColor(0)+fill() (RAW pixel value) instead of
    // setForegroundColor(0,0,0)+run("Fill","slice"). The latter goes through
    // the foreground colour and is LUT-dependent: on a binary mask carrying an
    // inverting LUT it could write 255 instead of 0, i.e. PAINT everything
    // outside the band as wound rather than clearing it - which is exactly the
    // rectangular-frame artifact seen in the outputs.
    setColor(0);
    fill();
    run("Select None");
}

// Pick the component that best matches what a scratch wound actually looks
// like, instead of just the biggest one (the strategy doc's "KeepBestParticle").
//
// Why: "keep the largest particle" only coincides with "keep the wound" while
// the wound IS the biggest object. Once the wound has nearly closed (late
// timepoints - one of these frames measured just 1.6% wound area) a random
// lateral artifact is easily larger, and the old rule then kept the artifact
// and threw the real wound away.
//
// Score per component:
//   + relative area
//   + longitudinal coverage (how much of the scratch direction it spans)
//   - distance of its centroid from the frame's centre axis
//   - a heavy penalty for touching a SIDE edge
//
// IMPORTANT nuance the "delete anything touching a border" rule gets wrong: a
// vertical scratch is SUPPOSED to run off the top and bottom of the frame -
// that is what a scratch does. Only the edges PERPENDICULAR to the scratch
// (left/right for a vertical scratch) indicate something that isn't the wound.
// Blanket edge removal would delete the wound itself.
function keepBestParticle(w, h, axis) {
    run("Select None");
    roiManager("reset");
    run("Analyze Particles...", "size=0-Infinity pixel add");
    n = roiManager("count");
    closeIfOpen("mask");
    newImage("wound", "8-bit black", w, h, 1);
    if (n == 0) { roiManager("reset"); return; }

    areas = newArray(n); covs = newArray(n); dists = newArray(n); edgeHit = newArray(n);
    centers = newArray(n);
    maxA = 0;
    for (i = 0; i < n; i++) {
        roiManager("select", i);
        getStatistics(aa);
        getSelectionBounds(bx, by, bw, bh);
        areas[i] = aa;
        if (aa > maxA) maxA = aa;
        if (axis == "Vertical") {
            covs[i] = bh / h;                              // spans top-bottom?
            centers[i] = bx + bw / 2.0;
            dists[i] = abs(centers[i] - w / 2) / (w / 2);
            if (bx <= 0 || (bx + bw) >= w) edgeHit[i] = 1; else edgeHit[i] = 0;
        } else {
            covs[i] = bw / w;                              // spans left-right?
            centers[i] = by + bh / 2.0;
            dists[i] = abs(centers[i] - h / 2) / (h / 2);
            if (by <= 0 || (by + bh) >= h) edgeHit[i] = 1; else edgeHit[i] = 0;
        }
    }
    if (maxA <= 0) maxA = 1;

    best = 0; bestScore = -999999;
    for (i = 0; i < n; i++) {
        sc = (areas[i] / maxA) + covs[i] - 0.5 * dists[i];
        if (removeEdgeTouching && edgeHit[i] == 1) sc -= 2.0;
        if (sc > bestScore) { bestScore = sc; best = i; }
    }

    // v5.14: keep the best particle PLUS any other particle that's clearly
    // the SAME scratch, just disconnected by a thresholding gap - i.e. one
    // whose centre lines up with the best particle's centre (a real scratch
    // stays roughly straight/curved along one axis; unrelated debris
    // elsewhere in the frame won't share that alignment). This fixes a real
    // bug: measured on 0002, a wound that was legitimately detected with a
    // wide, confident band on BOTH halves (rel 0.06-0.12 at the bottom, as
    // good as anywhere else) still lost ~49% of its area here because the
    // two halves ended up as separate particles and only the single best
    // one used to survive.
    centerBest = centers[best];
    alignTolPx = maxCoreHalfWidthPx * 2;
    minKeepFrac = 0.05;   // ignore tiny specks even if they happen to align
    selectWindow("wound");
    setColor(255);
    kept = 0;
    for (i = 0; i < n; i++) {
        if (i != best) {
            if (areas[i] < minKeepFrac * maxA) continue;
            if (abs(centers[i] - centerBest) > alignTolPx) continue;
            if (removeEdgeTouching && edgeHit[i] == 1) continue;
        }
        roiManager("select", i);
        fill();
        kept++;
    }
    print("     [particles] total=" + n + " kept=" + kept + " (aligned with the best one, tol=" + alignTolPx + "px)");
    roiManager("reset");
    run("Select None");
}

function keepLargestParticle(w, h) {
    roiManager("reset"); run("Analyze Particles...", "size=0-Infinity pixel add"); n = roiManager("count");
    closeIfOpen("mask"); newImage("wound", "8-bit black", w, h, 1);
    if (n == 0) return;
    maxArea = -1; maxROI = 0;
    for (i = 0; i < n; i++) { roiManager("select", i); getStatistics(area); if (area > maxArea) { maxArea = area; maxROI = i; } }
    selectWindow("wound"); roiManager("select", maxROI); setForegroundColor(255, 255, 255); run("Fill", "slice"); roiManager("reset");
}

// 1-D directional morphology (closing), restored from v1.9. ImageJ's
// Minimum/Maximum are circular, so a 1-D dilation is built with a 1 x N
// (or N x 1) box convolution on 32-bit: a pixel is "hit" whenever any
// foreground pixel lies within +/-L along the axis. Erosion = dilation of
// the complement. Dilation followed by erosion = closing along that axis
// only, so it re-joins a pinched scratch WITHOUT widening it into the banks.
// (v2.0 Hybrid ignored L entirely and only ever dilated once - fixed here.)
function dilate1D(axis, L) {
    N = 2 * L + 1;                                // odd: ImageJ requires odd kernels
    k = "";
    if (axis == "Vertical") { for (i = 0; i < N; i++) k = k + "1\n"; }   // N x 1
    else {                                                               // 1 x N
        for (i = 0; i < N; i++) k = k + "1 ";
        k = k + "\n";     // a macro kernel WITHOUT a trailing newline is
    }                     // parsed as a *square* kernel and errors out.
    run("32-bit");
    run("Convolve...", "text1=[" + k + "]");      // NOT normalised: sum of the window
    setThreshold(0.5, 1e30);                      // any foreground within +/-L
    run("Convert to Mask");
    if (is("Inverting LUT")) run("Invert LUT");
}

function reconnectAxis(axis, L) {
    dilate1D(axis, L);        // dilate along the axis
    run("Invert");            // erode = dilate the complement, then invert back
    dilate1D(axis, L);
    run("Invert");
}

// Reclaim smooth bays (restored from v1.9 - v2.0 Hybrid had reduced this to
// a no-op "Fill Holes"). Debris welded onto a cell bank by the step-4
// closing survives as an open BAY eating into the wound (Fill Holes alone
// cannot recover it, since the notch isn't enclosed). Fix: consider only
// bays (pixels BETWEEN wound on the same scan line, so the wound can never
// grow outward) and give back the ones whose ABSOLUTE texture is as low as
// bare substrate. Threshold is a % of the image's own median absolute
// texture, so it travels across microscopes/illumination without retuning.
function fillSmoothBays(target, w, h, axis, pct, maxBayPct) {
    if (!isOpen("abstex")) return;
    if (!isOpen(target)) return;

    selectWindow("abstex");
    T = (pct / 100.0) * median32();

    run("Duplicate...", "title=__smooth");
    setThreshold(-1e30, T);                        // bare substrate = low ABS texture
    run("Convert to Mask");
    if (is("Inverting LUT")) run("Invert LUT");

    selectWindow(target);
    run("Duplicate...", "title=__lane");
    fillSpans(w, h, axis, maxFillSpanPct);

    imageCalculator("Subtract create", "__lane", target);   // lane - wound = bays
    rename("__bay");

    selectWindow("__bay");
    run("Duplicate...", "title=__baysize");
    run("Analyze Particles...", "size=0-" + (maxBayPct/100)*w*h + " pixel show=Masks clear");
    rename("__smallbay");
    closeIfOpen("__baysize");

    imageCalculator("AND create", "__bay", "__smooth");     // ... that are smooth
    rename("__rec");
    imageCalculator("OR", "__rec", "__smallbay");
    rename("__rec");
    imageCalculator("OR", target, "__rec");                 // give them back

    closeIfOpen("__smooth"); closeIfOpen("__lane");
    closeIfOpen("__bay");    closeIfOpen("__rec");
    closeIfOpen("__smallbay");
    selectWindow(target);
    run("Fill Holes");
}

// Fill each scan line between its first/last foreground pixel. For a
// VERTICAL scratch the bays are horizontal notches, so the scan lines are
// rows; for a HORIZONTAL scratch they are columns. Result = the "lane":
// the wound plus every bay cut into it, nothing outside its own extent.
// Fill each scan line between its first/last foreground pixel. IMPORTANT
// caveat: this is only safe when the mask on that line really is the wound.
// A SINGLE stray pixel near each edge makes the "first..last" span cover the
// whole line, filling it edge to edge - repeated over many lines that yields
// the big rectangular blocks. maxSpanPct guards against this: lines whose
// span exceeds that fraction of the line length are treated as contaminated
// and skipped rather than filled.
function fillSpans(w, h, axis, maxSpanPct) {
    run("Select None");
    if (axis == "Horizontal") { nLines = w; len = h; } else { nLines = h; len = w; }
    maxSpan = (maxSpanPct / 100.0) * len;
    for (k = 0; k < nLines; k++) {
        if (axis == "Horizontal") makeLine(k, 0, k, len - 1);
        else                      makeLine(0, k, len - 1, k);
        p = getProfile();
        n = lengthOf(p);
        a = -1;
        for (i = 0; i < n; i++) if (p[i] > 0) { a = i; i = n; }
        if (a < 0) continue;                       // nothing on this line
        b = -1;
        for (i = n - 1; i >= 0; i--) if (p[i] > 0) { b = i; i = -1; }
        span = b - a + 1;
        run("Select None");
        if (span > maxSpan) continue;              // contaminated line - skip
        if (axis == "Horizontal") makeRectangle(k, a, 1, span);
        else                      makeRectangle(a, k, span, 1);
        // setColor+fill writes a RAW pixel value; setForegroundColor+run("Fill")
        // is LUT-dependent and can write the wrong value on an inverted mask.
        setColor(255);
        fill();
    }
    run("Select None");
}

// Median of a 32-bit image (histogram): getStatistics gives no median, so
// cumulate a fine histogram to the 50% point.
function median32() {
    nBins = 1000;
    getHistogram(hv, hc, nBins);
    tot = 0;
    for (i = 0; i < nBins; i++) tot = tot + hc[i];
    half = tot / 2;
    cum = 0;
    for (i = 0; i < nBins; i++) {
        cum = cum + hc[i];
        if (cum >= half) return hv[i];
    }
    return hv[nBins - 1];
}

// ============================================================================
// OVERLAY VISUALIZATION
// ============================================================================

// Standard, reliable "does this image ID still exist" check. The previous
// version checked getImageID() BEFORE ever selecting image index 1, so its
// very first comparison was against whatever window happened to be active
// on entry rather than against image #1 - it usually worked by luck, but
// could skip the last-opened image on some window layouts.
function imageExists(id) {
    for (i = 1; i <= nImages; i++) {
        selectImage(i);
        if (getImageID() == id) return true;
    }
    return false;
}

function fillBlend(srcID, maskName, inverse, r, g, b, op, outTitle) {
    // BUG FIXED (found by running the macro headless): the old blend multiplied
    // the base by (1-alpha) and the colour layer by alpha and added them - but
    // run("Multiply...") DOES NOTHING on an RGB image. Verified directly:
    //     setForegroundColor(255,255,0) + Fill -> R=255 G=255 B=0   (correct)
    //     then Multiply by 0.5             -> R=255 G=255 B=0   (unchanged!)
    // So neither layer was ever scaled, the Add just saturated, and the overlay
    // came out an arbitrary colour: a YELLOW wound was rendered BLUE, and the
    // red/magenta low-confidence alert palette never showed. Cyan happened to
    // survive, which is why only some colours looked wrong.
    // Fix: use ImageJ's own overlay compositing (an ARGB fill + Flatten), which
    // does alpha properly on RGB.
    if (!imageExists(srcID)) return;
    selectImage(srcID);
    run("Duplicate...", "title=__base");
    run("RGB Color");
    run("Select None");
    Overlay.remove;

    hasSel = false;
    if (isOpen(maskName)) {
        selectWindow(maskName);
        run("Select None");
        setThreshold(255, 255);
        run("Create Selection");
        resetThreshold();
        hasSel = (selectionType() != -1);
        selectWindow("__base");
        if (hasSel) {
            run("Restore Selection");
            if (inverse == 1) run("Make Inverse");
        } else if (inverse == 1) {
            run("Select All");          // no wound at all => everything is cells
        }
    }
    selectWindow("__base");
    if (selectionType() == -1) { rename(outTitle); return; }

    hx = "#" + hex2(round(op * 255 / 100)) + hex2(r) + hex2(g) + hex2(b);
    Overlay.addSelection("", 0, hx);
    run("Select None");
    run("Flatten");
    rename(outTitle);
    closeIfOpen("__base");
    selectWindow(outTitle);
}

// two-digit hex, for building #AARRGGBB overlay colours
function hex2(v) {
    if (v < 0) v = 0;
    if (v > 255) v = 255;
    h = toHex(round(v));
    if (lengthOf(h) < 2) h = "0" + h;
    return h;
}

function blendByAlpha(base, layer, a) {
    if (!isOpen(base) || !isOpen(layer)) return;
    if (a >= 1.0) { selectWindow(layer); run("Duplicate...", "title=__blend"); return; }
    if (a <= 0.0) { selectWindow(base);  run("Duplicate...", "title=__blend"); return; }
    selectWindow(base); run("Duplicate...", "title=__bx"); run("Multiply...", "value=" + (1 - a));
    selectWindow(layer); run("Duplicate...", "title=__lx"); run("Multiply...", "value=" + a);
    imageCalculator("Add create", "__bx", "__lx"); rename("__blend");
    closeIfOpen("__bx"); closeIfOpen("__lx");
}

// ============================================================================
// REPORT EXPORT
// ============================================================================

function writeReports(outDir) {
    n = rName.length;
    if (n == 0) return;
    if (doWriteCSV) saveCSVReport(outDir + "/SMART-Woundresults.csv");
    if (doWriteTXT) saveTXTReport(outDir + "/SMART-Woundresults.txt");
    if (doWriteXLS) saveXLSReport(outDir + "/SMART-Woundresults.xls");
    if (doExportParams) saveParameters(outDir + "/SMART-Woundparameters.txt");
}

function saveCSVReport(path) {
    s = "Image,Area_px,Area_um2,Wound_pct_of_frame,Confidence,Removed_objects,Magnification,Low_Confidence\n";
    for (i = 0; i < rName.length; i++) s += rName[i] + "," + rPx[i] + "," + rUm2[i] + "," + rPct[i] + "," + rConfidence[i] + "," + rRemovedObjects[i] + "," + rMag[i] + "," + rLowConf[i] + "\n";
    File.saveString(s, path);
}

function saveTXTReport(path) {
    s = "SMART-Wound Results\nImage\tArea_px\tWound_%\tConfidence\tLow_Confidence\n";
    for (i = 0; i < rName.length; i++) s += rName[i] + "\t" + rPx[i] + "\t" + rPct[i] + "\t" + rConfidence[i] + "\t" + rLowConf[i] + "\n";
    File.saveString(s, path);
}

function saveXLSReport(path) {
    // Genuine SpreadsheetML 2003 XML (this is a real, fully-functional Excel
    // format - "Excel XML Spreadsheet"), saved with a .xls extension because
    // that is what was asked for. Excel WILL show a one-time "the file
    // format and extension don't match" notice before opening it - that is
    // unavoidable without an external library (a true binary .xls/BIFF or a
    // true zipped .xlsx both need one; a macro can't build either from
    // scratch). Click through it and the file opens and behaves completely
    // normally, formulas and all. Switch the extension below to .xml instead
    // of .xls if the warning is worse than the label mismatch - same content
    // either way, Excel opens .xml SpreadsheetML files with no warning at
    // all.
    nl = "\n";
    s = "<?xml version=\"1.0\"?>" + nl;
    s = s + "<?mso-application progid=\"Excel.Sheet\"?>" + nl;
    s = s + "<Workbook xmlns=\"urn:schemas-microsoft-com:office:spreadsheet\"";
    s = s + " xmlns:ss=\"urn:schemas-microsoft-com:office:spreadsheet\">" + nl;

    hdr = newArray("Image","Area_px","Area_um2","Wound_pct_of_frame","Confidence","Removed_objects","Magnification");

    s = s + "<Worksheet ss:Name=\"Results\"><Table>" + nl;
    s = s + "<Row>";
    for (c = 0; c < hdr.length; c++) s = s + xlsCellStr(hdr[c]);
    s = s + "</Row>" + nl;
    for (r = 0; r < rName.length; r++) s = s + xlsResultRow(r);
    s = s + "</Table></Worksheet>" + nl;

    // Second sheet: only the rows flagged Low_Confidence, for quick manual
    // review without having to filter the full results sheet by hand.
    s = s + "<Worksheet ss:Name=\"Low_Confidence\"><Table>" + nl;
    s = s + "<Row>";
    for (c = 0; c < hdr.length; c++) s = s + xlsCellStr(hdr[c]);
    s = s + "</Row>" + nl;
    for (r = 0; r < rName.length; r++) if (rLowConf[r] == "1") s = s + xlsResultRow(r);
    s = s + "</Table></Worksheet>" + nl;

    s = s + "</Workbook>" + nl;
    File.saveString(s, path);
}
function xlsResultRow(r) {
    s = "<Row>";
    s = s + xlsCellStr(rName[r]);
    s = s + xlsCellNum(rPx[r]);
    if (rUm2[r] == "NA") s = s + xlsCellStr("NA"); else s = s + xlsCellNum(rUm2[r]);
    s = s + xlsCellNum(rPct[r]);
    s = s + xlsCellNum(rConfidence[r]);
    s = s + xlsCellNum(rRemovedObjects[r]);
    s = s + xlsCellStr(rMag[r]);
    s = s + "</Row>\n";
    return s;
}
function xlsCellStr(v) { return "<Cell><Data ss:Type=\"String\">" + xlsXmlEsc(v) + "</Data></Cell>"; }
function xlsCellNum(v) { return "<Cell><Data ss:Type=\"Number\">" + v + "</Data></Cell>"; }
function xlsXmlEsc(s) {
    s = replace(s, "&", "&amp;");
    s = replace(s, "<", "&lt;");
    s = replace(s, ">", "&gt;");
    return s;
}

function saveParameters(path) {
    s = "SMART-Wound PARAMETERS\n\n";
    s += "Background method=" + bgMethod + "\n";
    s += "Magnification=" + magLabel + " (scale factor=" + magScale + ")\n";
    s += "Texture radius=" + texRadius + " (post-scaling)\nTexture sigma=" + texSigma + "\nNorm sigma=" + normSigma + "\n";
    s += "Gap radius=" + gapRadius + "\nSpeck radius=" + speckRadius + "\nReconnect=" + reconnectPct + "\n";
    s += "Features used: Texture=" + useTexture + " Intensity=" + useIntensity + " Entropy=" + useEntropy + " Edges=" + useEdges + "\n";
    s += "Threshold method=" + threshMethod + "\n";
    s += "Bay filling=" + bayMode + "\n";
    s += "Drop edge-touching=" + removeEdgeTouching + "\nReject isolated debris=" + rejectDebris + "\n";
    s += "Confidence warning threshold=" + confidenceWarning + "%\n";
    File.saveString(s, path);
}

// ============================================================================
// FILE & COLOR HELPERS
// ============================================================================

function collectImages(dir, recurse) {
    imgList = newArray(0);
    if (!endsWith(dir, "/")) dir = dir + "/";   
    collectInto(dir, recurse);
    return imgList;
}

function collectInto(dir, recurse) {
    fl = getFileList(dir);                        
    for (i = 0; i < fl.length; i++) {
        name = fl[i];
        if (endsWith(name, "/")) {               
            if (recurse) collectInto(dir + name, recurse);
        } else if (isImageFile(name)) {
            imgList = Array.concat(imgList, dir + name);
        }
    }
}

function isImageFile(n) {
    n = toLowerCase(n);
    return (endsWith(n,".tif")||endsWith(n,".tiff")||endsWith(n,".jpg")||
            endsWith(n,".jpeg")||endsWith(n,".png")||endsWith(n,".bmp")||
            endsWith(n,".gif"));
}

// ESTA ES LA FUNCIÓN CLAVE QUE FALTABA PARA QUE ENCUENTRE LAS IMÁGENES
function trimSlash(s) {
    s = String.trim(s);
    while (endsWith(s, "/") || endsWith(s, "\\")) s = substring(s, 0, lengthOf(s)-1);
    return s;
}

function rgbOf(n) {
    if (n == "Yellow") return newArray(255, 255, 0); if (n == "Red") return newArray(255, 0, 0);
    if (n == "Green") return newArray(0, 200, 0); if (n == "Cyan") return newArray(0, 255, 255);
    if (n == "Magenta") return newArray(255, 0, 255); if (n == "Blue") return newArray(0, 0, 255);
    if (n == "Orange") return newArray(255, 165, 0); if (n == "White") return newArray(255, 255, 255);
    return newArray(255, 255, 255);
}

function hexToRGB(hex) {
    hex = replace(hex, "#", ""); hex = String.trim(hex);
    if (lengthOf(hex) < 6) return newArray(255, 255, 255);
    r = parseInt(substring(hex, 0, 2), 16); g = parseInt(substring(hex, 2, 4), 16); b = parseInt(substring(hex, 4, 6), 16);
    if (isNaN(r) || isNaN(g) || isNaN(b)) return newArray(255, 255, 255);
    return newArray(r, g, b);
}

function woundArea(n) {
    if (!isOpen(n)) return 0;
    selectWindow(n);
    run("Select None");
    getHistogram(wv, wc, 256);
    return wc[255];
}

function closeIfOpen(n) { if (isOpen(n)) { selectWindow(n); close(); } }
function closeROIManager() {
    if (isOpen("ROI Manager")) { selectWindow("ROI Manager"); run("Close"); }
}
function stripExt(n) { dot = lastIndexOf(n, "."); if (dot > 0) return substring(n, 0, dot); return n; }