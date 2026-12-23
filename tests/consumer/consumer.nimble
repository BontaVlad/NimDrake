# Minimal project that depends on an installed NimDrake. CI builds it outside
# the repository to check that the installed package works on its own.

version       = "0.1.0"
author        = "Sergiu Vlad Bonta"
description   = "Smoke test for an installed NimDrake package"
license       = "MIT"
srcDir        = "."
bin           = @["consumer"]

requires "nim >= 2.2.6 & < 3.0.0", "nimdrake >= 0.1.0 & < 1.0.0"
