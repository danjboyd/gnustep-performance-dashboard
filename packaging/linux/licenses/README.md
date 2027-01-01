# Runtime license texts

The license files of the GNUstep runtime Performance Dashboard's Linux AppImage bundles, copied
from upstream so `scripts/package-stage.sh` can write the AppImage's notices
without local checkouts of those projects (the gnustep-cli-new install does
not carry them).

| File | Upstream |
| --- | --- |
| `libs-base-COPYING.LIB` | gnustep/libs-base `COPYING.LIB` (last changed in `4b33151`) |
| `libs-gui-COPYING.LIB` | gnustep/libs-gui `COPYING.LIB` (`7afdd32`) |
| `libs-back-COPYING.LIB` | gnustep/libs-back `COPYING.LIB` (`250ebdf`; the same at the pinned `bf3b3ce`) |
| `libobjc2-COPYING` | gnustep/libobjc2 `COPYING` (`07758fe`) |
| `libdispatch-LICENSE` | swiftlang/swift-corelibs-libdispatch `LICENSE` (`9ccd785`), for libdispatch and the libBlocksRuntime built from the same source |
| `GPL-3.0.txt` | the GNU GPL version 3, for the GNUstep tools `defaults`, `gpbs` and `make_services` |
| `GPL-2.0.txt` | the GNU GPL version 2, Debian 13 `base-files` `/usr/share/common-licenses/GPL-2`, for `gdnc` (GPL-2.0-or-later) |
| `gnustep-packager-LICENSE` | danjboyd/gnustep-packager `LICENSE` (`34409b5`), for the vendored updater (GPUpdaterCore, GPUpdaterUI, gp-update-helper) |
| `llvm-LICENSE.TXT` | `llvm/LICENSE.TXT` of llvm-project 19.1.7 (Apache-2.0 WITH LLVM-exception), for the bundled llvm-symbolizer |
| `llvm-regex-COPYRIGHT` | `llvm/lib/Support/COPYRIGHT.regex` of llvm-project 19.1.7 (Henry Spencer's regex, in llvm-symbolizer) |
| `llvm-xxhash-LICENSE` | the BSD-2-Clause header of `llvm/lib/Support/xxhash.cpp`, llvm-project 19.1.7 (xxHash, in llvm-symbolizer) |
| `zlib-copyright` | Debian 13 `zlib1g` `copyright` (1:1.3.dfsg+really1.3.1-1+deb13u1), statically linked into llvm-symbolizer |
| `zstd-copyright` | Debian 13 `libzstd-dev` `copyright` (1.5.7+dfsg-1+deb13u1), statically linked into llvm-symbolizer |
| `gcc-runtime-library-exception-3.1.txt` | the GCC Runtime Library Exception 3.1, from Debian 13 `gcc-14-base` `copyright`; with `GPL-3.0.txt`, for the libstdc++ and libgcc code linked statically into llvm-symbolizer |

The llvm-symbolizer notices are checked against `packaging/linux/llvm-symbolizer.json`, which
names each file's SHA-256.

Monocypher's licence, for the copy compiled into gp-update-helper, is read from the
vendored `third_party/gnustep-packager-updater/objc/gp-update-helper/Source/monocypher/LICENCE.md`.
