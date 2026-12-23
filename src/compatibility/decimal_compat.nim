## The `decimal` package (`DecimalType` and `Decimal128`) plus a constructor
## that skips string parsing. The package uses assembly on x86 and portable C
## on every other 32/64-bit CPU.
import decimal
import decimal/decimal_lowlevel
export decimal

proc newDecimalFromInt*(raw: int64, scale: int8): DecimalType =
  ## Builds the DecimalType for the unscaled coefficient `raw` with `scale`
  ## fractional digits directly in mpdecimal, skipping string parsing.
  result = newDecimal(raw)
  result.x.exp = -mpd_ssize_t(scale)
