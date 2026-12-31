# Changelog

All notable changes to `moqlite` (and the optional `moqlite-perno` companion package) are documented in this file.

## [1.3.2] — 2026-12-31

### Changed
- **Package source layout (`src/` -> `src/moqlite/`)**: Moved all core `moqlite` source files (`__init__.mojo`, `_compat/`, `attr.mojo`, `constants.mojo`, `database.mojo`, `error.mojo`, `ffi.mojo`, `row.mojo`, `statement.mojo`, `value.mojo`) from `src/` into `src/moqlite/` and updated `pixi.toml`, `conda.recipe/recipe.yaml`, `test-compat-audit`, and docs accordingly.
  - **Rationale**: Mojo currently has a compiler/package collision issue when two `.mojoc` packages are precompiled from the same source folder name (`src/`) and define `enum`/`union`/struct types with the same names (e.g., `Mode`, `Result`, `Kind`, `KindTag`, `CaseStyle`, `OneOf`). Giving `moqlite` a unique directory/module root (`src/moqlite/`) allows packages to be imported together safely.
- **Version bump (`1.3.1` -> `1.3.2`)**: Bumped `moqlite` and companion `moqlite-perno` (`moqlite_perno/moqlite_perno/` unchanged) in lockstep across all manifests and `pixi-build` metadata checks.

## [1.3.0] — 2026-12-25

Release tagging (`v1.3.0`) follows pull request merge. This release migrates `moqlite` from `0.1.0` (`pyproject.toml`, Mojo `1.3.0.dev2026120205`) to stable Mojo `1.3.0` (`pixi.toml`, `osx-arm64` / `linux-64` / `linux-aarch64`), hardens type decoding and resource lifecycles, introduces the optional `moqlite-perno` async companion package, and adds comprehensive verification, conda recipes, and CI/release workflows.

### Added
- **Pixi workspace & `pixi-build-mojo` packaging**: Replaced `pyproject.toml` with `pixi.toml` targeting stable `mojo ==1.3.0`, `libsqlite >=3.40`, and platforms `osx-arm64`, `linux-64`, and `linux-aarch64` (`b3df497`).
- **Private stdlib isolation (`src/_compat/__init__.mojo`)**: Centralized all private `std.builtin.*` / `std.sys._*` imports, enum payload extraction, and the lock-free zero-TLS atomic BSS slot helper, enforced by `pixi run test-compat-audit` (`2d96a4f`, `b629f9d`, `3d0fc21`, `a4aefbb`, `c4d96ba`).
- **SQLite constants & `SqliteError` predicates**: Added and re-exported `SQLITE_IOERR` (10), `SQLITE_SCHEMA` (17), `SQLITE_AUTH` (23), `SQLITE_FORMAT` (24), `SQLITE_RANGE` (25), and `SQLITE_NOTADB` (26); added `SqliteError.is_interrupt()`, `is_corrupt()` (`SQLITE_CORRUPT` only), `is_mismatch()`, and `is_range()` (`2d96a4f`).
- **Database, Transaction, Savepoint & Statement API parity** (`2be2bdc`):
  - `Database.set_busy_timeout(ms)` (`<= 0` clears timeout; `> Int32.max` raises `SQLITE_RANGE`), `vacuum()`, `optimize()`, `integrity_check() -> List[String]`, `raw_handle() -> Int`, `interrupt_handle() -> InterruptHandle`.
  - `InterruptHandle` (`Defaultable, Equatable, TrivialRegisterPassable`, `is_valid()`, `interrupt()`) for safe cross-thread `sqlite3_interrupt`.
  - `changes64()` and `total_changes64()` on `Database`, `Transaction`, and `Savepoint`.
  - Stepped `Database.backup_to(dest, *, src_name="main", dest_name="main", pages_per_step=-1)` with transient `SQLITE_BUSY` / `SQLITE_LOCKED` retries.
  - `Statement.sql()` (non-freed), `column_optional_float64()`, `column_optional_bool()`, and `column_optional_blob()`.
  - Process-wide lock-free zero-TLS atomic BSS cache for the default 46-symbol `_SqliteApi` table (adding `sqlite3_changes64`, `sqlite3_total_changes64`, and `sqlite3_sql`), keeping per-path `OwnedDLHandle` loading for custom `library_path`.
- **Optional async companion package `moqlite_perno/` (`moqlite-perno`)** (`d442626`, `2c1e28e`, `2f148b7`, `6017453`):
  - Zero dependency on `perno` in core `moqlite` (`src/`).
  - `AsyncSqliteError`, `SendInterruptHandle`, `AsyncDatabase`, `AsyncPool`, and `AsyncPoolConfig` built on `perno` `v1.3.2` `Io.io_blocking`, `AsyncMutex`, `AsyncSemaphore`, and `StopToken` → `sqlite3_interrupt` cancellation.
  - Works uniformly across `FiberIo[DefaultProactor]`, `FiberIo[SimProactor]` (`perno.sim_run`), and `AnyIo`.
  - Closure-scoped `transaction` / `write_transaction` off the reactor thread and `AsyncPool` `:memory:` collapse determined authoritatively via `PRAGMA database_list;`.
- **Conda recipes & GitHub Actions workflows**:
  - `conda.recipe/recipe.yaml` (`moqlite`) and `moqlite_perno/conda.recipe/recipe.yaml` (`moqlite-perno`) using `rattler-build`, exact `pin_compatible('mojo-compiler', exact=true)`, `libsqlite >=3.40` (with `libsqlite` excluded from `host` dependencies to avoid `run_exports` tightening), `crashdb` cleanup, and consumer tests.
  - `.github/workflows/ci.yml` (`format`, `core`, `perno-companion`, and `package` jobs across `ubuntu-24.04`, `ubuntu-24.04-arm`, and `macos-15`, including `.conda` archive inspection).
  - `.github/workflows/release.yml` (strict 4-manifest / 6-field version & tag validation, 3-platform builds with archive inspection, and OIDC upload of 6 `.conda` artifacts to `prefix.dev/mojo-forge`).

### Changed
- **Breaking — `SqliteError` is no longer `ImplicitlyCopyable`**: `SqliteError` now conforms to `Copyable, Equatable, Movable, Writable` to avoid implicit heap `String` copies (`2d96a4f`).
- **Breaking — strict decoding & unsigned binding**: `_decode_column` strictly validates column bounds (`SQLITE_RANGE`), SQLite storage class, and numeric min/max bounds (`SQLITE_MISMATCH`) instead of silent coercion, narrowing truncation, or negative-to-unsigned wrap; `Float64`/`Float32` accept `REAL` or `INTEGER`; `Statement.bind` rejects `UInt`/`UInt64 > Int64.max` with `SQLITE_MISMATCH`; dynamic/permissive reads remain available via `SqlValue` and low-level `Row.get_*` / `Statement.column_*` accessors (`2be2bdc`).
- **Mojo `1.3.0` modernization**: Migrated all 6 `__enum` declarations to `enum` and `__union SqlValue` to `union SqlValue`; deduplicated shared query/exec helpers across `Database`, `Transaction`, and `Savepoint`; replaced string-based Span type matching in `Statement.bind` with compile-time element type checks restricted to stdlib `Span[Byte, _]` and `ImmSpan[Byte, _]` (`2d96a4f`, `1fff3c4`).
- **In-memory open behavior**: `Database.open` skips file-only `PRAGMA journal_mode = WAL` for `:memory:` databases while preserving explicit non-WAL modes (`2be2bdc`).

### Security & Hardening
- **Shared-library loading**: Loaded both default and custom `libsqlite3` handles with `RTLD.NOW | RTLD.LOCAL` (`e4448bb`).
- **Interior NUL & `c_int` bounds validation**: Rejected embedded `\0` bytes in SQL, database paths/URIs, `library_path`, `wal_checkpoint` / `backup_to` names, savepoint names, and named parameter lookups; bounded `c_int` arguments (`2be2bdc`, `e4448bb`).
- **Lifetime & UAF fixes**:
  - `StringSpan` / `StaticString` binds always use `SQLITE_TRANSIENT` (only `StringLiteral` uses `SQLITE_STATIC`) and `Optional` binds are properly qualified (`7ee580c`).
  - `Transaction.savepoint(ref self, name)` and `Savepoint.savepoint(ref self, name)` tie the returned `Savepoint` origin to `origin_of(self)` (`2be2bdc`).
  - `Transaction.__deinit__` checks `get_autocommit == 0` before running `ROLLBACK;` so error state after auto-rollback is preserved (`2be2bdc`).
  - `query_opt*` and `query_one*` always `reset()` statements via `try`/`finally`, preventing leaked busy read locks (`2be2bdc`).
  - `backup_to` finishes the backup handle before reading error state (`e4448bb`).
  - `_check_trailing_sql` rejects unterminated `/*` block comments and handles lone trailing semicolons cleanly (`2be2bdc`).
  - Low-level column accessors clamp out-of-range indices safely (`59ae46c`).
  - `moqlite_perno` fixes close race ordering, immutable closure `Database` access, `acq_rel` refcount ordering, SQLite NUL truncation, last-wins URI mode, and `file:` URI decoding rules (`2c1e28e`, `2f148b7`).

### Testing & Packaging
- Added `test_core`, `test_types_and_codec`, `test_reflection_and_ergonomics`, `test_transactions_and_concurrency`, `test_hardening` (including 10,000-cycle leak soak), `test_alloc_spy` (C interpose with `MOQLITE_REQUIRE_ALLOC_SPY=1`), 6 compile-fail fixtures with `tests/compile_fail/runner.mojo`, `test_mojoc_consumer`, `test_mojoc_perno_consumer`, `test_perno_async` (including live CTE `StopToken` interrupt, `AnyIo`, and `perno.sim_run` DST), `test_docs` (including `--perno`), and `bench_sqlite` (`2ebc291`, `b629f9d`).
- Added full Pixi task matrix including `test-all`, `test-asan`, `test-tsan`, `test-pixi-build`, `test-compat-audit`, and `-e perno test-perno-all` (`2ebc291`, `b629f9d`).
- Updated `.gitignore` to ignore `dist-conda/`.
