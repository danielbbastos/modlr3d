# Third-Party Notices

## Open CASCADE Technology (OCCT) 8.0.2

- **Version:** 8.0.2 (git tag `V8_0_2`)
- **Source:** https://github.com/Open-Cascade-SAS/OCCT/tree/V8_0_2
- **Website:** https://dev.opencascade.org
- **License:** GNU Lesser General Public License v2.1 with the Open CASCADE
  exception.
- **License texts:** [`ThirdParty/OCCT-LICENSES/LICENSE_LGPL_21.txt`](ThirdParty/OCCT-LICENSES/LICENSE_LGPL_21.txt)
  and [`ThirdParty/OCCT-LICENSES/OCCT_LGPL_EXCEPTION.txt`](ThirdParty/OCCT-LICENSES/OCCT_LGPL_EXCEPTION.txt)

OCCT is **statically linked** into this app as `ThirdParty/OCCT.xcframework`
(iOS device, iOS simulator and Mac Catalyst slices). It is unmodified upstream
OCCT 8.0.2, built with `scripts/build_occt_ios.sh`.

### Relinking

As required by LGPL v2.1 §6, you can replace OCCT with your own build and
relink the app:

- The complete source of this app is available under the MIT license (see
  [`LICENSE`](LICENSE)) at https://github.com/danielbbastos/openshape3d.
- `scripts/build_occt_ios.sh` rebuilds `ThirdParty/OCCT.xcframework` from an
  OCCT source tree (the script requires 8.0.2). Rebuild the xcframework, then
  rebuild the app in Xcode to produce a relinked binary.
