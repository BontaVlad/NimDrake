import nimib, nimibook
import ../cookbook_theme

nbInit(theme = useCookbook)

nbText: """
# Data Types

How DuckDB values map to Nim values, from a single date to a nested struct.

* [Objects and Rows](struct_mapping.html): read rows and structs straight into
  Nim objects.
* [Dates, Decimals and Other Values](scalar_types.html): dates, times,
  intervals, decimals, UUIDs, JSON, blobs, and enums.
* [Lists, Structs and Maps](complex_types.html): read nested values, from
  simple helpers to zero-copy views.
* [Arrow Interop](arrow_results.html): export results as Apache Arrow and
  query Arrow tables with SQL (optional feature).
"""
nbSave
