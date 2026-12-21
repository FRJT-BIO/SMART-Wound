========================================================================
  SMART-WOUND
========================================================================

A free, open-source ImageJ/Fiji tool that segments and quantifies the
cell-free area in in-vitro wound-healing (scratch) assays using local
image texture.

SMART-Wound (Scratch area Measurement and Analysis for Repair Tracking
in Wound Healing Assay) separates cells (textured) from the wound
(smooth) with a local standard-deviation texture map, a continuity-
tracked margin detector and image-adaptive plausibility checks, so the
migrating-cell front is delineated robustly across illumination
gradients and irregular / non-straight wounds, while the inter-cell gaps
of the confluent monolayer are not counted as wound. A nearly-closed
wound correctly measures as negligible area, and a per-image confidence
score flags uncertain frames for manual review.

SMART-Wound ships two interchangeable ways to run it, both implementing
the same pipeline and producing the same measurements:
  - macro/SMART-Wound.ijm    a self-contained ImageJ macro (no deps)
  - plugin/SMART-Wound_.jar  a pre-built Java plug-in for the Plugins menu

License : GNU General Public License v3.0 (see the LICENSE file)


  SMART-Wound can be run as a macro (A) or as a pre-built plug-in (B).
  Both open the same dialog and give the same results - pick whichever
  is easier.

  First, get the files: on the GitHub page click the green "Code" button
  and choose "Download ZIP" (or: git clone
  https://github.com/FRJT-BIO/SMART-WOUND.git), then unzip it.


------------------------------------------------------------------------
  A. RUN AS A MACRO  (no dependencies, recommended)
------------------------------------------------------------------------

  The macro is written natively in the ImageJ macro language and needs
  only a standard ImageJ/Fiji installation.

  Option 1 (Recommended) - run it from the menu (easiest):
     In ImageJ/Fiji open  Plugins > Macros > Run...  and select
     macro/SMART-Wound.ijm  from the unzipped folder.
     That is all - nothing to copy or install.

  Option 2 - copy the file:
     Copy  macro/SMART-Wound.ijm  into your  Fiji.app/macros  folder and
     run it the same way (Plugins > Macros > Run...), with the file
     always kept in one place.


------------------------------------------------------------------------
  B. RUN AS A PRE-BUILT PLUG-IN
------------------------------------------------------------------------

  Use  plugin/SMART-Wound_.jar  (or download it from the "Releases"
  page).

  Option 1 (Recommended) - install it from the menu (easiest):
     In ImageJ/Fiji open  Plugins > Install... , select
     SMART-Wound_.jar , then restart ImageJ/Fiji. It appears under
     Plugins > SMART-Wound...

  Option 2 - copy the file:
     Copy  SMART-Wound_.jar  into your  Fiji.app/plugins  folder and
     restart ImageJ/Fiji. Run it from  Plugins > SMART-Wound...

  No compilation or dependencies required.

  Which should I use? Either - they are built from the same algorithm
  and give the same results. The macro is the simplest (nothing to
  compile or install); the plug-in adds a Plugins menu entry and a
  scriptable API.

  Compatibility: the plug-in is built for Java 8, so it runs on
  ImageJ/Fiji installations bundling Java 8 or any newer Java.

  CZI / proprietary formats: open them with Bio-Formats (bundled in
  Fiji) before running, or process exported TIFF/PNG.


------------------------------------------------------------------------
  USAGE
------------------------------------------------------------------------

  Open  Plugins > SMART-Wound...  and set:

  Input directory     Folder of images. Leave empty to process the
                      image currently open instead.
  Output directory    Where results are written (batch mode). If empty
                      in batch, a SMART-Woundoutput folder is created
                      next to the input.
  Texture radius      Local-variance texture filter radius (default 5).
  Smoothing sigma     Gaussian smoothing of the texture map (default 6).
  Normalis. sigma     Divisive illumination normalisation (default 80).
  Threshold           Otsu (default), Default, Huang, Li, Triangle.
  Gap-fill radius     Closing radius that fills inter-cell gaps of the
                      monolayer (default 20). Min resolvable wound width
                      ~ 2x this value; lower it for nearly-closed wounds.
  Speck radius        Opening radius that removes small specks (def. 8).
  Sub-analysis band   Margin around the tracked wound band on the
   margin %            re-analysis pass (default 60).
  "No wound" cutoff   Relative texture-dip below which a well is called
                      fully healed (default 0.45).
  Min confidence %    Frames below this are flagged low-confidence
                      (default 70).
  Re-analyse low-     Run the pass-2 sub-analysis band (default on).
   confidence images
  Wound / Cells col.  Highlight colours (pick with a colour chooser or
                      type a hex code).
  Fill opacity %      Overlay opacity 0-100 (default 50).
  Save images         Save the highlighted images (batch).
  Image format        TIFF / PNG / JPEG.
  Magnification       Free-text label stored in the report (optional).
  um/px               Pixel size for areas in um^2. 0 = pixels only (NA
                      in the um^2 column).
  Recursive           Process sub-folders.
  Write CSV/TXT/XLSX  Report formats.
  Threads             Parallel workers (batch). Output is identical
                      regardless of this value.

  Supported inputs:  .tif .tiff .jpg .jpeg .png .bmp .gif

  Algorithm (adaptive two-pass):
    1. Texture map: Median -> Variance(radius) -> sqrt -> Gaussian(sigma).
    2. "Is there a wound at all?": scan the texture profile in central
       windows; if it never dips below its local baseline, report the
       well as fully healed (0%) instead of inventing a wound.
    3. Pass 1: whole-frame Otsu -> cell mask -> morphology -> invert to
       wound mask -> keep the best central band-shaped region.
    4. Confidence: coverage, row-to-row roughness, width CV, edge
       contact, inside-vs-outside texture ratio.
    5. Pass 2 (only if low-confidence): re-analyse with a continuity-
       tracked curved sub-analysis band so the threshold is judged
       against the local cell texture on each side, not one global value.
       Pass 2 supersedes pass 1, with plausibility guards.
    6. Edge cleanup: per-edge median smoothing + last-resort robust
       (median+MAD) edge model.
    7. Measure cell-free (wound) pixels; optionally convert to um^2.
    8. Highlight wound + cells on the ORIGINAL; low-confidence frames use
       a red/magenta alert palette and a _LOWCONF filename suffix.

  Outputs (in the output folder):
    - Wound_Area_Highlighted/<name>_Analyzed.<ext>  (wound coloured)
    - Cells_Highlighted/<name>_Analyzed.<ext>       (cells coloured)
    - SMART-Woundresults .csv / .txt / .xlsx
      columns: Image, Free_area_px, Free_area_um2, Wound_pct,
               Confidence, Low_Confidence, Magnification.
      The .xlsx also has a Low_Confidence worksheet (flagged frames).


------------------------------------------------------------------------
  BUILD FROM SOURCE
------------------------------------------------------------------------

  Option A - Maven (standard ImageJ ecosystem):
      mvn clean package
      -> target/SMART-Wound_-1.0.0.jar

  Option B - No Maven (self-contained script):
      ./build.sh
      -> SMART-Wound_.jar

  build.sh fetches the dependency-free ImageJ1 source, compiles it into
  a local ij.jar, then builds the plugin (targeting Java 8).

  Tests:
      ./build.sh
      mkdir -p .classes .test
      javac --release 8 -cp ij.jar -d .classes \
            src/main/java/SMART_Wound.java
      javac -cp ij.jar:.classes -d .test \
            src/test/java/TestSMARTWound.java
      java -Djava.awt.headless=true \
           -cp ij.jar:.classes:.test TestSMARTWound


------------------------------------------------------------------------
  HOW TO CITE
------------------------------------------------------------------------

  SMART-Wound is free to use under the GPL-3.0 license. If you use it
  in work that leads to a publication, please also cite the article
  describing the plug-in:

      Jimenez-Trinidad FR, Sardine A, et al. SMART-Wound: a
      user-friendly ImageJ plug-in for texture-based wound /
      scratch-assay quantification.
      DOI: to be added upon publication.

  A CITATION.cff file is included, so GitHub shows a "Cite this
  repository" button in the sidebar.


------------------------------------------------------------------------
  LICENSE
------------------------------------------------------------------------

  GNU General Public License v3.0 (see the LICENSE file).
  (c) 2024-2026 Francisco Rafael Jimenez-Trinidad and contributors.


------------------------------------------------------------------------
  ACKNOWLEDGEMENTS
------------------------------------------------------------------------

  Built on ImageJ (Wayne Rasband, NIH). Companion tool to Angio-CLEAN.
