import nimibook

var book = initBookWithToc:
  entry("NimDrake Cookbook", "cookbook", numbered = false)
  section("Basics", "basics/index"):
    entry("Installation", "installation")
    entry("Databases and Connections", "database_and_connections")
    entry("Running Queries", "query_execution")
    entry("Reading Results", "working_with_results")
    entry("Transactions", "transactions")
    entry("Tables from Nim Types", "schema_creation")
    entry("Errors and Troubleshooting", "troubleshooting")
  section("Data Types", "datatypes/index"):
    entry("Objects and Rows", "struct_mapping")
    entry("Dates, Decimals and Other Values", "scalar_types")
    entry("Lists, Structs and Maps", "complex_types")
    entry("Arrow Interop", "arrow_results")
  section("Advanced Recipes", "advanced/index"):
    entry("Loading Data Fast", "bulk_insert")
    entry("Prepared Statements", "prepared_statements")
    entry("Query DSL", "query_dsl")
    entry("User-Defined Functions", "user_defined_functions")
    entry("Query Nim Data with SQL", "in_memory_data")
    entry("Replacement Scans", "replacement_scans")
    entry("Threads and Concurrency", "concurrency")
    entry("Long-Running Queries", "long_running_queries")
    entry("Arraymancer Tensors", "tensors")
nimibookCli(book)
