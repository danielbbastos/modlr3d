# Third-Party Notices

## Open CASCADE Technology (OCCT) 8.0.1 + MitCAD Geometry Patches

- **Version:** 8.0.1 (git tag `V8_0_1`) with 419 geometry/modeling patches from `mitcad/Mitcad` and 1 local `openshape3d` fallback patch (`9001-blendfunc-constrad-legacy-fallback.patch`)
- **Upstream Source:** https://github.com/Open-Cascade-SAS/OCCT/tree/V8_0_1
- **Website:** https://dev.opencascade.org
- **License:** GNU Lesser General Public License v2.1 with the Open CASCADE
  exception.
- **License texts:** [`ThirdParty/OCCT-LICENSES/LICENSE_LGPL_21.txt`](ThirdParty/OCCT-LICENSES/LICENSE_LGPL_21.txt)
  and [`ThirdParty/OCCT-LICENSES/OCCT_LGPL_EXCEPTION.txt`](ThirdParty/OCCT-LICENSES/OCCT_LGPL_EXCEPTION.txt)

OCCT is **statically linked** into this app as `ThirdParty/OCCT.xcframework`
(iOS device, iOS simulator and Mac Catalyst slices). It is built from upstream
OCCT 8.0.1 with the patches listed in
[`ThirdParty/occt-patches/series`](ThirdParty/occt-patches/series) applied by
`scripts/build_occt_ios.sh`. All patched OCCT sources remain licensed under LGPL
v2.1 with the Open CASCADE exception, and the exact patch files are distributed
in this repository under [`ThirdParty/occt-patches/`](ThirdParty/occt-patches/).

### MitCAD OCCT Patchset & Local Patch

- **Source:** https://github.com/mitcad/Mitcad (commit `ab8bc64c756322cf4a6231696b8ef215fb8b25b5`, `third_party/vcpkg-ports/opencascade/`)
- **License:** MIT License ([`ThirdParty/occt-patches/LICENSE-MitCAD`](ThirdParty/occt-patches/LICENSE-MitCAD)) for the 419 MitCAD patches; LGPL v2.1 + OCCT exception for `9001-blendfunc-constrad-legacy-fallback.patch`.
- **Applied patches:** 419 MitCAD modeling/geometry patches + `9001-blendfunc-constrad-legacy-fallback.patch` (420 total, listed in [`ThirdParty/occt-patches/series`](ThirdParty/occt-patches/series), excluding MitCAD vcpkg/CMake/MSVC, Windows-only OSD, OpenGL/Visualization, and HLR patches).

### Relinking

As required by LGPL v2.1 §6, you can replace OCCT with your own build and
relink the app:

- The complete source of this app is available under the MIT license (see
  [`LICENSE`](LICENSE)) at https://github.com/danielbbastos/openshape3d.
- `scripts/build_occt_ios.sh` rebuilds `ThirdParty/OCCT.xcframework` from an
  OCCT 8.0.1 source tree and applies `ThirdParty/occt-patches/series`. Rebuild
  the xcframework, then rebuild the app in Xcode to produce a relinked binary.
