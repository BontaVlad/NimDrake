## Architecture shim exposing the `decimal` package (`DecimalType` and
## `Decimal128`) under one name. On non-x86 builds a stub raises instead.
when defined(i386) or defined(amd64):
  import decimal
  import decimal/decimal_lowlevel
  export decimal

  proc newDecimalFromInt*(raw: int64, scale: int8): DecimalType =
    ## Builds the DecimalType for the unscaled coefficient `raw` with `scale`
    ## fractional digits directly in mpdecimal, skipping string parsing.
    result = newDecimal(raw)
    result.x.exp = -mpd_ssize_t(scale)
else:
  {.warning: "Decimal support requires x86/amd64; DecimalType operations will raise on this architecture.".}
  type DecimalType* = object

  proc newDecimal*(input: string): DecimalType =
    raise ValueError.newException "Decimal only supported on x86/amd64 arch"

  proc newDecimalFromInt*(raw: int64, scale: int8): DecimalType =
    raise ValueError.newException "Decimal only supported on x86/amd64 arch"
