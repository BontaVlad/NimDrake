## The `decimal` package (`DecimalType`, `newDecimal` and its arithmetic) on
## every target, plus a constructor that skips string parsing.
##
## mpdecimal uses assembly on x86 and portable C on every other CPU, but the
## nimble `decimal` package hardcodes mpdecimal's 64-bit configuration and
## does not compile where `int` is 32-bit. There a vendored copy, patched to
## enable mpdecimal's 32-bit configuration, is used instead (`vendor/decimal`,
## see its VENDORED.md); both have 38-digit default precision. On 32-bit
## targets import Decimal through NimDrake rather than `import decimal`, which
## resolves to the nimble package there.
when sizeof(int) == 8:
  import decimal
  import decimal/decimal_lowlevel
else:
  import ./vendor/decimal/decimal
  import ./vendor/decimal/decimal/decimal_lowlevel
export decimal
export decimal_lowlevel

proc newDecimalFromInt*(raw: int64, scale: int8): DecimalType =
  ## Builds the DecimalType for the unscaled coefficient `raw` with `scale`
  ## fractional digits directly in mpdecimal, skipping string parsing.
  result = newDecimal(raw)
  result.x.exp = -mpd_ssize_t(scale)
