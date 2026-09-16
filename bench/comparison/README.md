# PostgreSQL storage comparison

A small application-level benchmark of TypedEAV, app-managed JSONB, and
conventional text EAV. Use smoke runs to check correctness and setup, then run
the standard profile repeatedly on an otherwise idle machine for comparisons.
There is no overall winner score: read, query, write, and storage costs are
reported separately.

## Run locally

From the gem repository, install the isolated bundle once:

```sh
BUNDLE_GEMFILE=bench/comparison/Gemfile BUNDLE_PATH="$PWD/bench/comparison/vendor/bundle" bundle install
./bench/comparison/run.sh --profile smoke --database-url postgresql:///postgres
```

The PostgreSQL role needs permission to create databases. The runner creates
a uniquely named `typed_eav_comparison_*` database, applies the gem's
migrations there, and drops its own database when finished. It refuses to
reuse an existing database. The supplied URL is for connecting to the server;
the harness does not use the application's database as its workload database.
Use `TYPED_EAV_BENCH_DATABASE_URL` to avoid putting credentials in shell arguments.

The default output is `bench/comparison/results/comparison.json` and
`comparison.md`. Give separate runs distinct basenames:

```sh
./bench/comparison/run.sh --profile standard --rounds 5 --samples 10 --output bench/comparison/results/standard-1
./bench/comparison/run.sh --profile wide --output bench/comparison/results/wide-1
```

Defaults are five rounds, one measured sample per round, one warmup, seed
12345, and a 30-second statement timeout. `--samples` adds repetitions within
each round. `--adapters` and `--workloads` accept comma-separated names for
focused optimization work. `--keep-database` retains the disposable database
for manual inspection; its name is recorded in the report. Run `--help` for
all options. A failed run writes the available evidence and exits unsuccessfully.

## Run in Docker

With Docker running, from the gem repository:

```sh
./bench/comparison/run-docker.sh --profile smoke
```

This builds the pinned Ruby bundle and runs PostgreSQL 17.7 in a dedicated
Compose project without publishing a database port. Reports are written to
the same local `results/` directory. The wrapper removes that project's
containers and database volume on exit; built images remain available for the
next run. `--keep-database` is useful only for local runs because Docker cleanup
removes the volume. An external PostgreSQL URL records the server actually
used; it does not claim the Docker image's version.

To check the correctness checker itself:

```sh
BUNDLE_GEMFILE=bench/comparison/Gemfile BUNDLE_PATH="$PWD/bench/comparison/vendor/bundle" bundle exec ruby bench/comparison/verification_test.rb
```

## Contenders

| Name | Storage and indexing |
| --- | --- |
| `typed_eav` | Current gem, its shipped migrations and indexes, and public APIs. |
| `jsonb` | One document on each host, cached application JSON Schema validation, document GIN. |
| `jsonb_indexed` | Same JSONB implementation plus expression indexes for queried scalar paths. |
| `text_eav` | Field definitions and entity/field/text-value rows, application validation and decoding, ordinary lookup indexes. |

Text EAV represents the implementation in this directory, not every EAV
library. Numeric comparisons cast text to numbers. JSONB hot-path indexes are
an explicit application maintenance choice. See the recorded DDL for the exact
index definitions used in a run.

The primary write path includes application validation, serialization, and
committed persistence. JSONB validates the resulting document; EAV validates
changed fields. Schemas and definitions are prepared outside the timed window.
Versioning is off and there are no custom business callbacks. This is a
comparison of application designs, including their different validation work,
not a claim that they implement every TypedEAV feature.

## Dataset and interpretation

The smoke profile uses 1,000 entities and 20 defined fields. Standard uses
100,000 and 20; wide uses 100,000 and 100. The deterministic generator mixes
integer, decimal, boolean, text, date, datetime, integer-array, and JSON values
with missing fields and explicit nulls. The report records the seed and actual
population. The same logical data and operation arguments go to each contender.

Reads materialize their results. Page reads load 100 entities; selected-field
reads request three fields. TypedEAV hydration uses the public
`typed_eav_hash_for` API with fresh host records, including for single-host
reads. Filtering and sorting return entity IDs. Writes
cover entity creation, changes by type, several changes in one save, and a
100-entity batch. Correctness checks run outside the measured window.

Measurements describe one client under warmed conditions. The runner clears
the ActiveRecord query cache between samples; caching explicitly performed
inside a public gem operation remains part of that operation. Value
associations are fetched afresh, and GC and normal
PostgreSQL durability remain enabled. Fixture loading and maintenance are not
write-throughput measurements. Repeated rounds rotate contenders. Each write
workload restores the original fixture values for the records touched by writes
and removes newly created records. Unrelated records and field definitions stay
in place; successive samples change the assigned values to avoid no-op updates.
Use `--workloads` for focused investigations. SQL-count and EXPLAIN diagnostics are collected
separately from headline timing. Storage is measured at the loaded baseline,
including host tables, before measured write churn. An operation means one
API call: a page or batch operation covers 100 entities, not one value.

Decimals in this dataset have two fractional digits and bounded magnitudes;
JSONB encodes them as JSON numbers and all adapters return `BigDecimal` values.
This workload does not test arbitrary-precision JSON number serialization.
Dates and datetimes use canonical ISO strings in JSONB, with default B-tree
expression indexes for their range comparisons in the indexed configuration.

Use the generated Markdown for a readable comparison and retain its companion
JSON with raw samples, errors, environment, indexes, and plans. Do not publish
smoke timings as representative results or silently discard failures. A result
applies to its recorded PostgreSQL version, hardware, dataset, and indexes;
it does not establish cold-cache, concurrent, multi-tenant, or production
performance. Before a README claim, repeat the standard run on an otherwise
idle machine and include both wins and regressions.
Commit the code used for published results; the report records the commit,
dirty-worktree flag, dependency versions, and a source digest. The checker
verifies sampled fixture records, null/missing cases, rejection of an invalid
integer, and every measured operation; it does not certify every possible
validation or gem feature.

## Profile TypedEAV operations

After the comparison finishes, run profiling separately:

```sh
BUNDLE_GEMFILE=bench/comparison/Gemfile BUNDLE_PATH="$PWD/bench/comparison/vendor/bundle" bundle install
BUNDLE_GEMFILE=bench/comparison/Gemfile BUNDLE_PATH="$PWD/bench/comparison/vendor/bundle" bundle exec ruby bench/comparison/profile.rb --profile standard
```

This uses a separate disposable database with the same fixture size. It writes
`results/profile-standard.json`, a Markdown summary, and StackProf CPU dumps.
Five calls per case record wall time and allocations without sampling; a
separate CPU-sampling pass records SQL events and ActiveRecord instantiations.
Create profiling is sustained append work: the sampling pass adds records after
the five plain calls. Selective write resets use DELETE/INSERT outside timing;
normal dead tuples and autovacuum activity remain part of the run.
SQL event durations include client/driver overhead and are not isolated server
execution time. Inclusive CPU frame counts overlap and must not be added.

The profiler also exercises existing public alternatives: one nested-attribute
assignment instead of repeated setters, and preloading values before a semantic
batch write. They retain ordinary saves and callbacks and run the same fixture
checks, but are diagnostic experiments, not production changes or proof of
equivalence for every gem feature.

It also profiles single-record `typed_eav_hash` and `typed_eav_value` calls
on fresh host instances, including present, explicit-NULL, and missing values,
plus single-field and combined filter queries. These cases exercise the instance
APIs directly; the comparison adapter's read cases continue using `BulkRead`.
The hash profile includes the same result normalization as comparison reads;
the scalar profile checks the getter's native return value directly.

`batch_upsert_reduced_semantics` separately measures the existing
`bulk_upsert_typed_eav_values(..., acknowledge_reduced_semantics: true)` API.
It checks the affected-row count and persisted values. The API casts and
validates each value but omits host saves, persistence callbacks, and versioning.
Keep this result separate from semantic-write timings; it is not an equivalent
replacement when those behaviors are required. Upsert results are TypedEAV-only
diagnostics, not a comparison against batched upserts in the other adapters.

Do not run profiling concurrently with a comparison whose timings you intend
to use.

## Methodology references

- [PostgreSQL JSONB indexing](https://www.postgresql.org/docs/17/datatype-json.html#JSON-INDEXING)
- [PostgreSQL benchmark good practices](https://www.postgresql.org/docs/17/pgbench.html#PGBENCH-GOOD-PRACTICES)
- [EXPLAIN and instrumentation overhead](https://www.postgresql.org/docs/17/using-explain.html)
- [JSON Schemer](https://github.com/davishmcclurg/json_schemer)

The older optimization scripts in `bench/` are separate experiments. This
harness does not rerun or promote the retired storage tournament.
