## The `uuid4` package (`Uuid`, `uuid4()`, `initUuid`, `$`) in every string
## mode.
##
## Under `--strings:sso` the nimble `uuid4` package does not compile: its
## `hexify` uses `fmt"{byte:02x}"`, which trips a Nim stdlib bug there
## (strformat.nim: ``expression 'result[idx]' is immutable, not 'var'``). With
## SSO a vendored copy, patched to format the hex digits with `toHex`, is
## used instead (`vendor/uuid4`, see its VENDORED.md); without SSO this is the
## nimble package. Under SSO import Uuid through NimDrake rather than
## `import uuid4`, which resolves to the nimble package and fails to compile.
when defined(nimsso):
  import ./vendor/uuid4/uuid4
else:
  import uuid4
export uuid4
