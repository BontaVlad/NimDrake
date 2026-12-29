# Vendored `uuid4` (`--strings:sso` builds only)

A patched copy of the Nim [`uuid4`](https://github.com/vtbassmatt/nim-uuid4)
package, used by `src/compatibility/uuid4_compat.nim` **only under
`--strings:sso`** (when `nimsso` is defined). Otherwise NimDrake uses the
regular nimble dependency (`requires "uuid4"`), and this directory is never
compiled.

- Upstream: https://github.com/vtbassmatt/nim-uuid4
- Commit: `b3d820fd8800c4b7bd3b236db1526434aa652bff` (package version 0.9.3)
- License: MIT (`LICENSE.md`)

## Why

`hexify` formats each byte with `fmt"{byte:02x}"`. Under `--strings:sso`,
Nim's `strformat.formatInt` does not compile (checked with Nim 2.4.5):

```
strformat.nim(406, 18) Error: expression 'result[idx]' is immutable, not 'var'
```

`hexify` is not generic, so importing the package is enough to break the
build. `uuid4-sso.patch` (one line) formats the digits with `strutils.toHex`
instead, which gives the same lowercase output.

Drop this copy once a Nim release fixes `strformat` under SSO.

## Contents

`uuid4.nim` is upstream's `src/uuid4.nim`, unmodified except for the patch.
Not vendored: upstream's tests, docs and nimble file.

## Re-vendoring

```bash
git clone https://github.com/vtbassmatt/nim-uuid4 /tmp/nim-uuid4
git -C /tmp/nim-uuid4 checkout <commit>
V=src/compatibility/vendor/uuid4
cp /tmp/nim-uuid4/src/uuid4.nim /tmp/nim-uuid4/LICENSE.md $V/
(cd $V && patch -p1 < uuid4-sso.patch)
```

Then update the commit above and run the suite with `--strings:sso`.
