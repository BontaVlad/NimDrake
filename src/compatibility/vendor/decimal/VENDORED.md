# Vendored `decimal` (32-bit targets only)

A patched copy of the Nim [`decimal`](https://github.com/inv2004/nim-decimal)
package, used by `src/compatibility/decimal_compat.nim` **only when `int` is
32-bit** (e.g. `-d:nimdrakeTarget=linux-armv7`). On 64-bit targets NimDrake
uses the regular nimble dependency (`requires "decimal"`), and this directory
is never compiled.

- Upstream: https://github.com/inv2004/nim-decimal
- Commit: `94043c19f9a4e9ece322d24d8a4564ed090eab00` (package version 0.0.4)
- License: (MIT or Apache-2.0) for the Nim wrapper (`LICENSE-MIT`,
  `LICENSE-APACHEv2`), Simplified BSD for mpdecimal (`LICENSE-BSD-mpdecimal`).

## Why

The package wraps mpdecimal, which supports 32-bit platforms
(`CONFIG_32`, the configuration CPython's `decimal` uses there). But the
package hardcodes the 64-bit configuration, so it does not compile when `int`
is 32-bit. `decimal-32bit.patch` (27 changed lines) enables the existing
32-bit configuration:

- `mpdecimal.h`: select the ABI from the `-DCONFIG_32` / `-DCONFIG_64` that
  `decimal_lowlevel.nim` already passes, instead of forcing 64-bit.
- `decimal_lowlevel.nim`: enable its `CONFIG_32` block (it tested a Nim
  define nobody sets), and spell its constants with Nim names
  (`high(uint32)`, `csize_t`, … instead of C's `UINT32_MAX`, `csize`).
- `decimal.nim`: keep the 38-digit default precision on 32-bit
  (`mpd_defaultcontext` would give 18 there).

Every change only takes effect when `sizeof(int) == 4`.

## Contents

Upstream files, unmodified except for the patch: `decimal.nim`,
`decimal/decimal.nim`, `decimal/decimal_lowlevel.nim` and
`decimal/mpdecimal_wrapper/generated/` (the mpdecimal sources the package
compiles). Not vendored: upstream's raw `mpdecimal_sources/`, tests and docs.

## Re-vendoring

```bash
git clone https://github.com/inv2004/nim-decimal /tmp/nim-decimal
git -C /tmp/nim-decimal checkout <commit>
V=src/compatibility/vendor/decimal
cp /tmp/nim-decimal/{decimal.nim,LICENSE-MIT,LICENSE-APACHEv2,LICENSE-BSD-mpdecimal} $V/
cp /tmp/nim-decimal/decimal/{decimal.nim,decimal_lowlevel.nim} $V/decimal/
rm -rf $V/decimal/mpdecimal_wrapper/generated
cp -r /tmp/nim-decimal/decimal/mpdecimal_wrapper/generated $V/decimal/mpdecimal_wrapper/
(cd $V && patch -p1 < decimal-32bit.patch)
```

Then update the commit above and run `just cross-test linux-armv7 <board>`.
