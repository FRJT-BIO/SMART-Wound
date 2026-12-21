# SMART-Wound

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

**A free, open-source ImageJ/Fiji tool that segments and quantifies the cell-free area in in-vitro wound-healing (scratch) assays using local image texture.**

SMART-Wound (**S**cratch area **M**easurement and **A**nalysis for **R**epair
**T**racking in Wound Healing Assay) separates cells (textured) from the wound
(smooth) with a local standard-deviation texture map, a continuity-tracked margin
detector and image-adaptive plausibility checks, so the migrating-cell front is
delineated robustly across illumination gradients and **irregular / non-straight
wounds**, while the inter-cell gaps of the confluent monolayer are *not* counted
as wound. A nearly-closed wound correctly measures as negligible area, and a
per-image **confidence score** flags uncertain frames for manual review.

SMART-Wound ships **two interchangeable ways to run it**, both implementing the
same pipeline and producing the same measurements - use whichever you prefer:

- **`macro/SMART-Wound.ijm`** - a self-contained **ImageJ macro** (no plugins or
  dependencies; runs on any standard ImageJ/Fiji).
- **`plugin/SMART-Wound_.jar`** - a pre-built **Java plug-in** for the Plugins menu.

<p align="center">
  <img src="docs/icon.png" width="120" alt="SMART-Wound icon">
</p>

---

SMART-Wound can be run **as a macro** (A) or **as a pre-built plug-in** (B).
Both open the same dialog and give the same results - pick whichever is easier.

First, get the files: on this GitHub page click the green **Code** button and
choose **Download ZIP** (or run
`git clone https://github.com/FRJT-BIO/SMART-WOUND.git`), then unzip it.

## A. Run as a macro (no dependencies, recommended)

The macro is written natively in the ImageJ macro language and needs only a
standard ImageJ/Fiji installation.

- **Option 1 (Recommended) - run it from the menu (easiest):** in ImageJ/Fiji
  open **Plugins > Macros > Run...** and select **`macro/SMART-Wound.ijm`** from
  the unzipped folder. That is all - nothing to copy or install.
- **Option 2 - copy the file:** copy **`macro/SMART-Wound.ijm`** into your
  **`Fiji.app/macros`** folder, then run it the same way
  (**Plugins > Macros > Run...**), with the file always kept in one place.

## B. Run as a pre-built plug-in

Use **`plugin/SMART-Wound_.jar`** (or download it from the
[latest release](https://github.com/FRJT-BIO/SMART-WOUND/releases)).

- **Option 1 (Recommended) - install it from the menu (easiest):** in ImageJ/Fiji
  open **Plugins > Install...**, select **`SMART-Wound_.jar`**, then **restart**
  ImageJ/Fiji. It appears under **Plugins > SMART-Wound...**.
- **Option 2 - copy the file:** copy **`SMART-Wound_.jar`** into your
  **`Fiji.app/plugins`** folder and **restart** ImageJ/Fiji. Run it from
  **Plugins > SMART-Wound...**.

No compilation or dependencies required.

> **Keep the underscore in `SMART-Wound_.jar`.** ImageJ only scans a plug-in JAR
> whose file name contains an underscore; renaming it to `SMART-Wound.jar` makes
> the plug-in invisible (it will not appear in the menu). The underscore shows
> only in the file name - the menu command is still **SMART-Wound...**.

> **Which should I use?** Either - they are built from the same algorithm and give
> the same results. The macro is the simplest (nothing to compile, nothing to
> install); the plug-in adds a menu entry under Plugins and a scriptable API.

> **Compatibility:** the plug-in is built for **Java 8** (class file version 52),
> so it runs on ImageJ/Fiji installations bundling Java 8 or any newer Java.

> **CZI / proprietary formats:** open them with **Bio-Formats** (bundled in Fiji)
> before running, or process exported TIFF/PNG.

---

## Usage

Run it (**Plugins > SMART-Wound...** for the plug-in, or **Plugins > Macros >
Run...** for the macro). Both open the **same dialog**:

| Field | Meaning |
|---|---|
| **Input directory** | Folder of images to process. *Leave empty to process the currently open image instead.* |
| **Output directory** | Where results are written (batch mode). If empty in batch, a `SMART-Woundoutput` folder is created next to the input. |
| **Magnification** | Objective magnification `4X/5X/10X/20X/40X` - scales the resolution-dependent radii (default **5X**). |
| **Scratch axis** | Orientation of the wound: `Vertical` (default) / `Horizontal` / `Auto`. |
| **Pixel size (um/px)** | Pixel size for areas in um². `0` = report area in pixels only (NA in the um² column). |
| **Background method** | `Gaussian blur` (default) / `Rolling ball` / `Median`. |
| **Shading correction** | `Subtract (additive)` (default) or `Divide (flat-field)`. |
| **Threshold** | Auto-threshold: `Otsu` (default) / `Triangle` / `Default` / `Huang`. |
| **Texture radius** | Radius of the local-variance texture filter (default **5**). |
| **Debris/scratch filter radius** | Median pre-filter that suppresses debris and plate-scoring marks (default **5**, `0`=off). |
| **Illumination sigma** | Sigma of the divisive illumination normalisation (default **80**). |
| **Gap fill radius** | Closing radius that fills inter-cell gaps (default **20**). Min resolvable wound width ~ 2× this. |
| **Repair rows below % of median width** | Re-open rows whose measured width falls below this % of the median (default **35**, `0`=off). |
| **Trim rows above % of median width** | Trim rows whose width exceeds this % of the median (default **250**, `0`=off). |
| **Edge-model strength (k × MAD)** | Robustness of the median+MAD edge model used on difficult frames (default **4**). |
| **Sub-analysis band margin %** | Margin around the tracked wound band on the re-analysis pass (default **60**). |
| **"No wound" cutoff** | Relative texture-dip below which a well is called fully healed (default **0.45**). |
| **Min confidence warn %** | Frames scoring below this are flagged low-confidence (default **70**). |
| **Overlay opacity %** | Highlight opacity, 0-100 (default **50**). |
| **Wound / Cells colour** | Highlight colours; pick a named colour or **`Custom (hex)`** and type a hex code in the fields below. |
| **Image format** | TIFF / PNG / JPEG. |
| **Drop objects touching the side edges** | Remove regions that touch the left/right (or top/bottom) border (default **on**). |
| **Reject isolated debris** | Discard small geometric debris not part of the wound (default **on**). |
| **Re-analyse low-confidence images** | Run the pass-2 sub-analysis band on low-confidence frames (default **on**). |
| **Apply local texture baseline to ALL images** | Texture-envelope normalisation on every frame, not only re-analysed ones (default **off**). |
| **Edge model on ALL images** | Apply the robust edge model to every frame (default **off**). |
| **ALWAYS band re-analysis** | Force the sub-analysis band on every frame (default **on**). |
| **Save highlighted images** | Save the wound/cells overlays (batch). |
| **Write reports (CSV/TXT/XLSX)** | Report formats. |
| **Recursive subfolders** | Process sub-folders. |
| **Save QC maps + debug log** | Write a `QC_Maps/` folder (texture + wound-mask PNGs) and `SMART-Wounddebug.txt` (default **off**). |

Supported inputs: `.tif .tiff .jpg .jpeg .png .bmp .gif`.

### Algorithm

SMART-Wound uses an **adaptive two-pass** engine on top of a texture pipeline:

1. **Texture map** - local standard deviation: `Median(debris)` -> `Variance(radius)`
   -> `sqrt` -> `Gaussian(sigma)`.
2. **Is there a wound at all?** The texture profile is scanned in central-band
   windows; if it never dips below its own local baseline, the well is reported
   as **fully healed (0 %)** rather than letting a threshold invent a wound.
3. **Pass 1** - whole-frame Otsu (dark) on the normalised texture -> cell mask;
   closing (Gap-fill) -> Fill Holes -> opening (Speck) -> invert to a wound mask;
   keep the best (central, band-shaped) connected region.
4. **Confidence** - band coverage, row-to-row roughness, width CV, frame-edge
   contact, and the inside-vs-outside texture ratio.
5. **Pass 2 (only if low-confidence)** - re-analyse the SAME frame with a
   **continuity-tracked, curved sub-analysis band** around the wound, so the
   threshold is judged against the local cell texture on each side instead of
   one global value. Pass 2 supersedes pass 1, guarded by absolute-plausibility
   checks (with a dedicated mini-wound regime for nearly-closed scratches).
6. **Edge cleanup** - independent per-edge median smoothing, plus a last-resort
   robust (median + MAD) edge model on difficult frames.
7. **Measure** the cell-free (wound) pixels; optionally convert to um^2.
8. **Highlight** - wound- and cells-coloured overlays on the **original** image;
   **low-confidence** frames use a red/magenta alert palette and a `_LOWCONF`
   filename suffix.

### Outputs

In the output folder:

- `Wound_Area_Highlighted/<name>_Analyzed.<ext>` - wound coloured.
- `Cells_Highlighted/<name>_Analyzed.<ext>` - cells coloured.
- `SMART-Woundresults.csv`, `.txt`, `.xlsx` - columns:
  `Image, Free_area_px, Free_area_um2, Wound_pct, Confidence, Low_Confidence, Magnification`.
  The `.xlsx` additionally has a **Low_Confidence** worksheet listing only the flagged frames.

---

## Build from source

### Option A - Maven (standard ImageJ ecosystem)

```bash
mvn clean package
# -> target/SMART-Wound_-1.0.0.jar
```

If Maven says the parent version doesn't exist, set the `<version>` of
`pom-scijava` in `pom.xml` to the latest from
https://github.com/scijava/pom-scijava/releases .

### Option B - No Maven (self-contained script)

```bash
./build.sh
# -> SMART-Wound_.jar  (also produces ij.jar for tests)
```

`build.sh` fetches the dependency-free ImageJ1 source from GitHub, compiles it
into a local `ij.jar`, then builds the plugin (targeting Java 8). This is what
the CI uses.

### Tests

```bash
./build.sh
mkdir -p .classes .test
javac --release 8 -cp ij.jar -d .classes src/main/java/SMART_Wound.java
javac -cp ij.jar:.classes -d .test src/test/java/TestSMARTWound.java
java -Djava.awt.headless=true -cp ij.jar:.classes:.test TestSMARTWound
```

The suite checks the texture segmentation on synthetic images, largest-vs-all
component selection, calibration, the CSV/TXT/XLSX reports (including that the
`.xlsx` is a valid Office Open XML workbook), and that multi-threaded results are
identical to single-threaded.

---

## How to cite

SMART-Wound is free to use under the GPL-3.0 license. If you use it in work that
leads to a publication, please **also cite the article describing the plug-in**:

> Jimenez-Trinidad FR, Sardine A, et al. SMART-Wound: a user-friendly ImageJ
> plug-in for texture-based wound / scratch-assay quantification.
> **DOI: to be added upon publication.**

A [`CITATION.cff`](CITATION.cff) file is included, so GitHub shows a
**"Cite this repository"** button in the sidebar.

## License

[GNU General Public License v3.0](LICENSE) (c) 2024-2026 Francisco Rafael Jimenez
Trinidad and contributors.

## Acknowledgements

Built on [ImageJ](https://imagej.net) (Wayne Rasband, NIH). Companion tool to
[Angio-CLEAN](https://github.com/FRJT-BIO/ANGIO-CLEAN).
