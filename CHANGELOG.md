# Changelog

All notable changes to SMART-Wound are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/).

## [1.0.0]
### Added - first public release
- **SMART-Wound** segments and quantifies the cell-free area in in-vitro
  wound-healing (scratch) assays from phase-contrast microscopy, using a
  texture-based margin detector (local standard deviation) with a
  continuity-tracked sub-analysis band, image-adaptive plausibility checks, and
  a per-image **confidence score** that flags uncertain frames for manual review
  without halting batch processing.
- Shipped two interchangeable, identical-result ways to run it: the
  **`SMART-Wound.ijm`** macro (`macro/`) and the pre-built **`SMART-Wound.jar`**
  plug-in (`plugin/`). Both open the same dialog and implement the same pipeline.
- Image conditioning: background subtraction (Gaussian blur / rolling ball /
  median), additive or flat-field shading correction, a debris/scratch median
  pre-filter, and divisive illumination normalisation.
- Scale-aware morphology, largest-region or multi-region selection, closed-well
  ("no wound") detection, and a robust median+MAD edge model for difficult
  frames.
- Highlighted wound/cells overlays on the original image, free fill opacity and
  colour choice (named or custom hex), and reports in **CSV**, **TXT** and a
  dependency-free **XLSX** (Results + Low-Confidence sheets).
- Optional **QC maps + debug log** output for troubleshooting.
- Optional calibration (um/px) for areas in um^2; batch processing with
  recursive subfolders.
- Self-contained `build.sh` (no Maven required) and a headless test suite.
