# Changelog

## Unreleased

- Added: writes to a domain whose tables state `required_filters` of their own check that a new
  reference names no hidden row (the `:hidden` checks of `metadata.reference_conditions`).
- Fixed: a stream of host SQL that its reader stops early asks the server for an answer before
  the connection goes back to the pool, and closes it if there is none within a second. Before,
  the next read got a connection that did not answer. A stream read to its end costs nothing more.
- Security: a write holds the rows that it refers to until its commit (`LOCK IN SHARE MODE`). Another
  transaction could move or delete such a row between the check and the commit, and the
  written row then referred to another tenant's row or to none. The user of the database
  needs only `SELECT` on the other table. A write can now end with
  an error of the category `:deadlock_detected`: repeat it.
- Security: an upsert that writes the tenant column, or has it in its conflict target, changes the
  row that it finds only if that row has the same tenant already, compared byte by byte.
  Otherwise it is a `:cardinality_mismatch`. The adapter
  reports this as `stored_tenants`. Needs the matching `selecto`.
- Security: for a host with several tenants, or without a limit, an insert, update or upsert
  checks that a referenced row has the tenant of the row that refers to it. Needs the matching
  `selecto`.
- Fixed: a write to a table whose tenant column has the type `UUID`, and is declared as `uuid`, takes the
  tenant in capital letters too. Before, it found no row.
- Fixed: `introspect_table/3` gives one association for a foreign key of several columns, by
  the column that is not the tenant's, and pairs a second column as `source_scope_key` and
  `target_scope_key`. `unpaired_keys` lists any further columns. Before, each
  column was an association of its own.
  `has_many` and many-to-many associations use the column that the foreign key references,
  not the first one of the primary key.
- `introspect_table/3` with `expand: true` also finds a many-to-many association whose join
  table has a tenant column, alone, with a foreign key of its own or as part of the other
  two. `:tenant_field` names the column, `tenant_id` by default. Before, that association
  was missing from a generated domain.
- Fixed: the `:timeout` of a read or write limits the whole call. Before, the statement that
  first asks for the columns of a table had the driver's 15 seconds, so
  `Selecto.execute(query, timeout: 2_000)` waited 16 seconds for a server that did not
  answer, and a write with `timeout: 1_000` could wait 15 seconds and then still be sent.
  It needs the `selecto` of the same release.
- Security: a new row whose foreign key leads to one table or another by a type column is
  held to the row that its type names, in an insert, in each row of a batch and in an
  upsert that inserts, as an update was. Before, it was stored when the foreign key's own
  table had a row of that number, and could name another tenant's row of the other table.
  It is refused with `:cardinality_mismatch`, and the whole write is rolled back. The row
  is read again by its primary key. A row that cannot be found by it is refused with
  `:query_rule_not_evaluable`: a key from a column default or an expression, zero for an
  `AUTO_INCREMENT` column, no primary key, or a `BEFORE INSERT` trigger.
- Breaking: an update that only the guard of a reference keeps from its rows is a
  `:cardinality_mismatch`, whatever count was expected. Before, it was a success with no rows
  if none was expected. Needs the matching `selecto`.
- Breaking, with the matching `selecto`: `hours_between` and `fractional_days_between` from or to a
  time without a zone are refused if the query has a timezone other than UTC, as they are for a
  date. Before, that timezone was ignored, and a day with a clock change had 24 hours.
- Changed: a connection that the adapter opens over TCP sets `nodelay: true`. Before, each
  prepared statement could wait about 40 ms. A `nodelay` in the host's `:socket_options` wins.
- Fixed, with the matching `selecto`: a set operation whose operand has a CTE, and the category
  `:fulltext_index_missing` of a search without its index. A limited subquery in `IN`, `ANY` or
  `ALL` is refused as `:unsupported_feature`.
- Breaking: a read for a public caller ends after five seconds with `:query_timeout`. Set
  `public_read_timeout` on the engine to change it, or to `0` for no limit. Before, it had the
  limits of any other read. The host's own reads are as before.
- Fixed: a stricter `max_statement_time` of the session holds beside the `:timeout` of a read. Before,
  the longer `:timeout` replaced it. Both need the matching `selecto`.
- Security: two tenants that write one key to two tables that share their keys, such as
  users and profiles, at the same moment can no longer both be stored. An insert checks
  its key again after the row is written, waits for another transaction's uncommitted row
  of that key, and is refused with `:cardinality_mismatch`. Before, both were stored for a
  key that the server generates, and for any key under `READ COMMITTED`.
- Changed: a write that opens its own transaction runs at `READ COMMITTED`, whatever the
  session's default. A transaction of the host, `Selecto.transaction` included, keeps its
  level. Under `REPEATABLE READ`, the server's default, two of them that each write a user
  and its profile can deadlock, with the reason `:deadlock_detected`; use
  `READ COMMITTED` there too. A server with `binlog_format=STATEMENT` refuses writes at
  that level.
- Breaking: a write or transaction whose `COMMIT` got no definite answer fails with
  `:transaction_outcome_unknown`, and its connection is closed. Before, it was
  `:transaction_failed` for a write and `:commit_outcome_unknown` for a transaction, and
  the errors 1180 (error during COMMIT), 1053 (shutdown) and 1317 (killed) read as if
  nothing had been saved.
- Breaking: a `COMMIT` that the server refuses, such as a deadlock (1213) or a lock timeout
  (1205), fails with `:execution_failed` and the reason, as at a statement. Before, it was
  `:transaction_failed` with the name of the driver's exception.
- Breaking for development: the tests with `--include requires_db` use the server that `SELECTO_MARIADB_HOST` and `SELECTO_MARIADB_PORT` name, and fail without them. Before, they used port 3306 on this machine.
- Fixed: an insert or upsert that names a row it may not, such as another tenant's, and
  also leaves out a column without a default is refused with `:cardinality_mismatch`, as
  on the other databases. Before, it was `:execution_failed` with the category
  `:not_null_violation`. No row was written either way.
- Security, breaking: a write is refused with `:cardinality_mismatch` when the row that it leaves meets the conditions of none of the associations that take its key to different tables, such as a note whose type is changed to `"vendor"` while its key names a customer. Before, it was stored. The rows are read again in the same transaction, by the primary key of the table; without one, such a write is refused with `query_rule_not_evaluable`. Needs the matching `selecto`.
- Breaking: a write whose value is not one of its field's type is refused with
  `:invalid_value` and the field's name, before any statement: text, a fraction or a
  boolean for an integer, `3` for a boolean, a number for a string, a `DateTime` or
  `"2026-02-30"` for a date, a map for a text column. Before, the server converted what
  it could, such as `1.5` to `2`. Text that reads as a number is still taken.
- Fixed: a JSON boolean that is cast to a boolean is 1 or 0. Before, `true` was 0 as well.
- Security, breaking: a primary key that the database makes is checked, in the same transaction, against the tables that share it. Before, a new profile could get the `id` of another tenant's user. It is refused with `:cardinality_mismatch`. An insert that leaves such a key to another default than `AUTO_INCREMENT` is refused with `query_rule_not_evaluable`.
- Results change: a JSON null read as text, by a path (`"metadata.zone"`) or by
  `json_extract_text`, is `nil`, as on PostgreSQL. Before, it was the text `"null"`,
  which `{"metadata.zone", nil}` did not find.
- Changed: a text search without the FULLTEXT index it needs fails with a message
  that says so and the category `:fulltext_index_missing`, before `:database_error`.
  `capability(:text_search)` has `requires: :fulltext_index`.
- Fixed: `string_agg`, and the list column of a tagging join, run. Before, the
  delimiter was a parameter, which `GROUP_CONCAT ... SEPARATOR` does not take, and
  the server refused the statement.
- Security: a foreign key guard with `presence: :optional` refuses a key that names
  another tenant's row and takes one that names none, for rows that share the key of
  the row they refer to. Before, such a guard was unknown.
- Security: a host's limit inside an `or` or `not` compares text as it is stored,
  also when the caller filters by one of the same conditions. Before, an update or
  delete could reach rows that differ from the limit in case, accents or trailing
  spaces.
- Results change: an insert that a query limits compares text in the query's
  ordinary filters under the column's collation, as reads do. Before, it compared
  them exactly and refused `"ACTIVE"` under the filter `"active"`. Needs the
  `selecto` release that tells the caller's filters from the host's.
- Breaking: a date or time assigned to an epoch column is stored as an epoch.
  Before, its digits were stored, such as `20260112030000`.
  `docs/read_clocks.md` of selecto says how to find and repair such rows.
- Writes accept a time with an offset, and a `DateTime` in another zone, which failed before.
- Security: the tenant guard of a reference takes a list of tenants, so that a write
  under a limit such as `{"tenant_id", {:in, [7, 8]}}` cannot refer to another
  tenant's row. Needs the `selecto` release that sends the list.
- A write that a query limits compares text in the query's ordinary filters under
  the column's collation, as the query does. Only the host's limits and the tenant
  compare it as it is stored. Needs the `selecto` release that tells them apart;
  with an older one, every filter on those columns compares as before.
- The lock file takes `decimal` 3.2.1, which fixes
  [EEF-CVE-2026-137152](https://osv.dev/vulnerability/EEF-CVE-2026-137152): a long
  text could stall the parser. A host's own lock file decides for the host, so
  update `decimal` there too.
- Breaking: updates and deletes compare dates and times as reads do, so they choose the rows that
  a read of the same filter shows: values without an offset in the zone of the
  enforced query, else the host's or UTC, and epoch columns with fractions
  of a second. See the changelog of selecto, and review deletes.
- Results change: a cast of text with an offset, such as
  `2026-03-08T15:30:00+09:00`, to `utc_datetime` gives its UTC time. MariaDB's
  own cast ignores the offset.
- Support `date_trunc` (`Selecto.Expr.date_trunc/2`), returning a `DATETIME`. A
  named time zone is refused.
- A number in a JSON path names an array element or an object key, whichever the
  value there has, in `json_text` computed values, JSON extraction and JSON path
  existence, as on PostgreSQL. Before, `["a", 0]` on `{"a":5}` gave `5` and on
  `{"a":{"0":7}}` the whole object, because MariaDB treats a single value as the
  first element of an array. A path may start with an index, as in `$[0].name`,
  which was refused.
- `execute/4` ends within its `:timeout` on every connection, and the adapter
  declares `supports?(:execute_timeout)`: every statement gets it as `max_statement_time`,
  so the connection and the host's transaction stay. A held connection whose
  statement did not end closes, and its transaction is rolled back. Before, a
  timeout did nothing on a held connection, and elsewhere left the statement
  running on the server. Writes honour an explicit `:timeout` too.
- Security: an update under a scope is refused (`:query_rule_not_evaluable`) and
  rolled back when it wrote another number of rows than it had locked. A row that
  came to match in between was not checked.
- `in_transaction?/1`: whether the caller holds a transaction on its connection.
- Normalize public read refusals to `%Selecto.Error{code, type, details}` and
  support opaque rollback reasons from the core transaction boundary. Native
  call sites use the core 0.6 `configure!/3` constructor; lazy read failures
  raise `Selecto.Error` directly where streams are supported.

- `days_between` computed values: `DATEDIFF` of the two dates.
- `supports?(:rollup_without_grouping)` is true: MariaDB's `WITH ROLLUP` has
  no `GROUPING()`, so callers that need the subtotal marker (the selecto_api
  engine handler's `grouping` column) refuse with `unsupported_feature`
  instead of failing in the database.
- Generated-SQL guards against code planted by a role with DBA-level access
  are removed, as in selecto-perl: the TEMPORARY-shadow refusals of reads,
  streams and writes (`temporary_shadow`, `temporary_table_shadow`), the
  session comparison after every read, catalog read, stream batch and write
  statement (`session_state_changed`), and the KILL retries of Selecto's own
  ROLLBACK and ROLLBACK TO SAVEPOINT (a failed one closes the connection or
  fails the caller's transaction, as before after the retries).
  Kept: the session check before each operation, zone-independent TIMESTAMP
  scope comparisons, the result-cut check, the lock probe, the write's
  metadata lock, InnoDB and trigger checks and post-image re-read. A simple
  or joined read sends 16 protocol commands, from 20 and 21. README gains
  What the host must provide.
- A negated IN write predicate (the read's NOT IN) renders its Decimal
  operands with the inequality class, as the read does: a Decimal of more than
  38 fraction digits stays bare there (exact) instead of refusing.
- Write predicates render a Decimal operand as reads do (`(? + 0)` to 38
  fraction digits; a wider one refuses in = and IN), so a write touches the
  rows its read returns.
- A :uuid field over BINARY(16) storage reads and writes its 16 raw bytes as
  given again; the :uuid write rule also checks context values.
- A Decimal in one of Selecto's own comparisons (every operator, IN and
  BETWEEN) renders as `(? + 0)`. MariaDB rounded a bare Decimal into an
  indexed INT or DECIMAL key (`i = 1.5` matched 2, `p = 1.5050000001` matched
  1.505), before this branch too; `(? + 0)` compares exactly on indexed and
  plain INT, BIGINT UNSIGNED, BIT, DECIMAL, DOUBLE and VARCHAR columns for a
  value of at most 38 fraction digits (the sum keeps 38). A value with more
  stays bare in <>, NOT IN and range comparisons, where it compares exactly,
  and refuses typed (`parameter_unbindable`, `:decimal_range`) in = and IN,
  where an indexed key rounds it. Host SQL text (EXISTS strings, raw CTEs,
  `{:param, _}` markers) binds as written.
- The value rules refuse only what MariaDB gets wrong (a Decimal past nine
  9-digit words); writes refuse only NaN/infinite Decimals and years past
  9999, and year 0 binds. Text written to a `:uuid` field must read as a
  UUID, as a filter's must (`invalid_value`, `parameter_unbindable`).
- A value MariaDB cannot bind faithfully refuses typed (`parameter_unbindable`)
  in reads and writes before it runs: a NaN or infinite Decimal (stored as
  0), a Decimal past nine 9-digit words (reads only), a date or datetime
  outside the years 0 to 9999 (stored as 0000-00-00), and a float special
  atom. Streams enumerate
  in any process, again, and after a halt (see selecto_db_mysql).
- A failure while a stream is enumerated (a refused stored value, a server
  error, a timeout) raises `Selecto.Error` typed as the non-stream
  read would return it, instead of a RuntimeError carrying only a message.
- A NaN or infinite Decimal param refuses typed (`parameter_unbindable`)
  instead of being sent as text, which MariaDB compares as 0.
- A LATERAL join MariaDB cannot render refuses typed (`lateral_unsupported`) instead of raising.
- A nested fragment holding a `?` without params refuses typed
  (`placeholder_count_mismatch`) instead of binding a value of the statement
  around it.
- A raw CTE's text must be plain definitions, comments allowed; every name it
  defines counts (several in one text, comments before them, backtick or
  double-quoted names), and text that does not parse refuses `raw_cte_unparsed`.
  A plain CTE or VALUES list name (letters, digits, underscores, and in any case
  not a word any supported dialect reserves) is written unquoted in its definition and every root and join naming it, so a
  mixed-case list root reads its list and host SQL naming it unquoted reads it
  too. Raw text may be iodata with `{:param, value}` markers; text this adapter
  would lex differently refuses `raw_cte_unparsed` (see the README). A query
  member the read does not use no longer makes every read refuse
  `tenant_scope_missing`. Raw text with `/*M!` comments refuses `raw_cte_unparsed`. A raw CTE's `?` placeholders must match its params one to one (none outside literals without params, where one in a string, comment or quoted name stays text; none in a literal with params; no params beside `{:param, value}` markers), or it refuses `raw_cte_params_mismatch` instead of raising or binding a value of the statement around it; a raw CTE inside a subquery join is read in this dialect. A nested fragment with a backslash literal whose placeholders NO_BACKSLASH_ESCAPES or ANSI_QUOTES would move refuses `placeholder_ambiguous`.
- Only a query's root reads a CTE or VALUES list of its name, and only when its
  domain declares no `source_schema`; joined schemas, through tables and
  declared tables stay tables (`cte_name_collision`). A root named like one of
  its own lists reads the list, even where a table of that name exists. CASE
  subqueries count like filter subqueries; a raw CTE no longer raises `BadMapError`. An embedded query missing its
  required tenant refuses `tenant_scope_missing` instead of raising.
- CTE and VALUES names follow Selecto's single rule: a table read anywhere in
  the statement (filter subqueries and declared non-association joins included)
  named like a list defined anywhere refuses (`cte_name_collision`), and a name
  defined twice with different lists refuses (`cte_name_redefined`) unless the
  two sit in different set members. A domain rooted on a CTE reads the CTE. It
  replaces this adapter's `nested_cte_shadowing` check, which missed a later CTE
  seen from a body's subquery or nested body under `WITH RECURSIVE`, and a
  root's closure CTE read by a CTE body's closure join with the same id. Bodies
  whose own CTE is named like a different one of the root now refuse
  (`cte_name_redefined`) even two levels down, where MariaDB read the body's own.
- A values-backed schema with a long id answers: its generated CTE name passed 64
  characters and the read failed. Generated names are bounded.
- `system_versioning_asof` joins the session check: anything but `DEFAULT` refuses
  generated and mixed reads, streams and writes (`invalid_session`), and a write's
  trigger that sets it is undone and refused. A post-image guard read the past and
  passed a scoped update that moved a row out of scope. Text wholly the host's
  still reads what the host asked for.
- A governed write to a SEQUENCE refuses (`sequence_target`); an INSERT reset it.
  `TABLE_TYPE` decides, so `NO_TABLE_OPTIONS` cannot hide one, and a view refuses too.
- `sql_select_limit` and `div_precision_increment` join the session check. A limit
  cut reads silently and a write's capture, so a trigger moving an uncaptured row
  out of scope committed; a mis-declared upsert target passed at limit 1.
- A statement Selecto built pins `group_concat_max_len`, `max_error_count` and
  `max_recursive_iterations`: JSON_ARRAYAGG stopped at 5434 of 8000 elements and
  depth 2500 at 1001 rows. A result still cut, or NULL over `max_allowed_packet`,
  fails with `result_cut`; harmless warnings past the session's cap do not. MariaDB
  10.3.4 is the floor.
- A guard no longer passes on its own failure: a killed shadow check or lock
  probe keeps its error (only "no such table" and its kin mean absent), and an
  unreadable autocommit refuses the write. A write whose RELEASE SAVEPOINT failed
  is undone, or the connection closes, so the host's COMMIT cannot store it.
- Every Selecto transaction ending is `COMMIT` or `ROLLBACK AND NO CHAIN NO
  RELEASE`, sent as statements: MyXQL's callbacks send the bare form, which at
  `completion_type` 1 opened a transaction the host's next write was lost in
  and at 2 closed the connection.
- Reads and streams at `autocommit=0` keep the host's connection, variables and
  locks: `DBConnection.run/3` closed a connection whose status changed. They run
  as written, so their snapshot stays until the host ends it.
- Text wholly the host's runs in the host's session: no `time_zone`, `sql_mode` or
  TEMPORARY refusal, only the encoding one. It must be a read by its first word
  (`hand_built_not_a_read`), and its row locks act as the driver's would: held in a
  host transaction, ended with the read alone. Where a read runs as written, the first word is the check, and MariaDB never EXPLAINs: that runs a table-less CTE's functions twice.
  SHOW, EXPLAIN and DESCRIBE answer as the driver does. A statement Selecto built
  that carries a host fragment keeps every guard.
- The lock probe settles no default database and table-only grants through a
  table the role can see, and fails closed.
- Selecto sends no ROLLBACK for a transaction it does not own: a failed undo in a
  host's text transaction closes the held connection instead.
- An idle read or stream at `autocommit=1` is `START TRANSACTION READ ONLY` ended by
  ROLLBACK (R55).
  A read that reaches a write refuses (`read_only_read`). Under `LOCK TABLES` a
  read runs as written; the lock probe is prepared, never executed.
- A write or `transaction/3` on a pid in a host transaction refuses
  (`unowned_transaction`) and leaves it alone; under table locks it refuses
  (`host_table_locks`).
- A failed session check reports its own error, never `session_state_changed`.
  KILL QUERY is `query_canceled` with code 1317.
- Every governed write, `:many` included, takes the table's metadata lock
  and is refused unless the table is InnoDB (`non_transactional_engine`): a
  row trigger SIGNAL left partial changes on MyISAM, MEMORY and Aria
  (w3exrev18 item 32).
- A TEMPORARY table shadowing the target (invisible to information_schema,
  so every engine, key and trigger check read the base table) is refused for
  every write, detected through SHOW CREATE TABLE after the metadata lock
  (`query_rule_not_evaluable`, reason `temporary_table_shadow`; w3exrev18
  item 27).

- A deadlock (1213) or lock wait timeout (1205) while a guarded write takes
  its metadata or key lock or reads the catalog keeps its retryable
  `deadlock_detected` / `lock_timeout` category instead of becoming
  `query_rule_not_evaluable` (w3exrev17 MEDIUM).
- On MEMORY, MyISAM, Aria and other non-InnoDB tables, a write that could
  still be refused after its statement (an expected row count, an upsert,
  any command of a multi-command batch) is refused up front after the
  metadata lock (`transaction_unsupported`, `non_transactional_engine`): the
  rollback could not undo it (w3exrev17 item 26a). Plain `:many` writes
  still apply.

- Write and upsert savepoint names carry a random nonce instead of a
  counter: MariaDB replaces a same-named savepoint, so a host savepoint named
  like the counter could be replaced and then released by the write
  (w3exp5 item 20). README: row-level triggers that modify other rows are
  allowed and are the schema owner's responsibility.

- README: documents the post-image check's limits, including that row-level
  triggers modifying other rows are outside the guarantee.

- A write on a connection inside the caller's transaction runs under its own
  savepoint: a refusal after its DML (a post-image violation) rolls that DML
  back even when the caller ignores the error and commits, and the caller's
  transaction stays usable (w3exrev16 item 18).

- Guarded inserts, updates and upserts take a shared metadata lock on the
  table (`SELECT 1 FROM t LIMIT 0` in the write's transaction) before any
  engine or trigger catalog read, so a concurrent CREATE TRIGGER waits for
  the commit instead of slipping in between the check and the write
  (w3exrev16; three-connection race test).

- TW-09 post-image: a guarded UPDATE locks its rows' keys (FOR UPDATE) and
  re-reads them after the statement under the scope (host-exact); a row that
  left it rolls the write back with `query_rule_violation`. The key must be
  the table's whole single-column primary key and the table InnoDB (views
  and non-unique keys are refused). A guarded INSERT on a table with a
  BEFORE INSERT trigger is refused (`query_rule_not_evaluable`): such a
  trigger can rewrite the key the re-read looks the row up by. AFTER INSERT
  triggers keep working; a row one rewrote outside the guard is
  `query_rule_not_evaluable` (typed_insert_admission TA005). A tenant upsert
  carrying a post-image needs an InnoDB table without INSERT or UPDATE
  triggers, else it is refused. Every column the scope compares is
  compared by its stored bytes in these re-reads. Live tests.

- `column_catalog/2`: information_schema `COLUMN_TYPE` with ` collate
  <COLLATION_NAME>`, the verified metadata for SelectoUpdato's in-process
  candidate check (query_enforced_scalar v2). Live test.

- Live test: a host predicate on a computed value's CASE conditions (eq, IN,
  nested computed predicate) and on a joined schema's computed predicate
  compares exactly.

- Live test: a required filter on a computed predicate compares its body
  exactly, and association `where` policies confine joins, collections,
  through bridges and retargets exactly ('S1' and 's1 ' never match a
  's1' pin; a retarget onto a where-confined association returns only the
  policy's rows), with text and unrecognised policy column types.

- Live test: DECIMAL and DATETIME(3) columns declared with custom type
  names that contain "char" or "text" (`charge_amount`, `context_ts`) stay
  guarded in reads and writes. `char varying` and `national varchar` stay
  exact.


- Write predicates, re-reads and reference guards follow Selecto's
  three-way type classification. Columns that are undeclared, of unknown
  type or untyped (a command without field types) use the guarded form
  `(col = ? AND (COLLATION(col) = 'binary' OR <bytes>))`, so a host `<>` on
  an undeclared DATETIME or DECIMAL column keeps PostgreSQL's semantics.
  Live tests cover host predicates of every shape, temporal and undeclared
  columns, parameterised and custom text types, and a refused through scope
  key.


- Every statement the adapter sends (reads, streams, writes, re-reads,
  probes, the session check) runs as `SET STATEMENT
  optimizer_switch='subquery_cache=off' FOR ...`. MariaDB's subquery cache
  keys a correlated subquery's outer references under the column's
  collation, so an outer `'T7'` (or `'t7 '`) reused the result for `'t7'`
  whatever exact comparison the SQL used. This leaked through-association
  joins on the default optimizer and scope-key retargets with semijoin=off.
  The setting applies per statement and never changes the host's session.
  Savepoint statements cannot carry it and hold no subquery.


- UUID columns are text (CHAR(36), or MariaDB's native UUID type), as
  `type_name/1` maps them. `:uuid_text_storage` makes filters bind the string
  form, so text-stored UUID tenants are readable and compare exactly. BINARY(16)
  UUID storage is not supported on these adapters.
- Live tests: retargets onto scope-key-confined relations (both strategies,
  one and two hops, engine tenant and required filter, including a
  case-variant scope).


- UUID tenant and site columns (`:uuid`, `:binary_id`) in write predicates,
  guarded-insert re-reads, upsert targets and reference guards compare by
  their stored bytes, unconverted. That is exact for CHAR(36)/VARCHAR and
  BINARY(16) storage alike. Live tests now cover through-association scope
  pairs (INT and VARCHAR roots, bridges and targets, declared and undeclared
  bridges, both scope namings) and UUID tenants.


- Upserts no longer use `ON DUPLICATE KEY UPDATE`. It fires on the primary
  key and every unique index, so an upsert whose assigned id belonged to
  another row overwrote that row. The declared conflict target must now be
  exactly one whole-column unique index of an InnoDB table, or the upsert is
  refused (`:write_capability_missing`, code
  `:unsupported_upsert_conflict_target`). In the write's transaction the
  adapter probes the target. If the row exists, it is locked with FOR UPDATE
  and updated by the target. If not, the row is inserted inside a savepoint.
  On a duplicate, the savepoint is rolled back and the target's row is locked
  and updated. If no such row exists, the typed unique violation stands
  (`SelectoDBMariaDB.Upsert`). A failed savepoint rollback never replaces the original error, a
  deadlock included. Tenant and site columns of the target compare exactly.
  The upsert preview shows the INSERT branch.

- A write preview reports its logical parameters, each value once, as
  `params` (see the README's "Write previews"). The exact tenant compare binds its value a second time. When that
  happens, the statement's placeholders in order are in `bind_params`.
  Execution always binds every placeholder.


- Tenant and site columns compare exactly (`:exact_tenant_compare`). Reads
  are covered by Selecto. Write predicates on `metadata.tenant_fields`, the
  guarded-insert re-read and reference-guard tenants compare the column's
  utf8mb4 bytes as well, so tenant `'t1'` never updates, deletes, admits or
  references a `'T1'` or `'t1 '` row. The same holds for utf16 and latin1
  columns. A column typed as a non-text value keeps the plain comparison.
- Every read, stream and write first checks the session on the connection it
  uses, once per call. The time zone must be UTC (`UTC`, `+00:00`, `Etc/UTC`,
  or `SYSTEM` on a UTC server, never `GMT`). The client, connection and
  results character sets must be utf8mb4. sql_mode must be strict. Otherwise
  the call is refused before any statement runs: reads and streams get a
  `:connection_error` with category `:invalid_session`, writes get
  `:invalid_connection`. Only the failing setting is named.
- Server errors 1264, 1265, 1292, 1366, 1367, 1406 and 1690 are category
  `:data_violation`, 1213 is `:deadlock_detected` and 1205 is
  `:lock_timeout`. All were `:database_error` before. A deadlock victim keeps
  its category inside a host transaction.
- A read or stream that returns a zero date, a zero month or day, or year 0
  (storable outside strict mode) fails as a query error with SQLSTATE
  `22008` and category `:datetime_field_overflow`, instead of handing back an
  invalid date.
- An empty input to a rollup returns PostgreSQL's grand-total row
  (`:rollup_without_empty_total`).


- Guarded inserts (a captured query predicate or tenant scope) are admitted
  on storage semantics (`typed_insert_admission`, `typed_insert_precision`):
  after the portable candidate check, the INSERT runs in the write
  transaction and the row is re-read by its declared single-column primary
  key under the predicate, so DECIMAL rounding and collations decide; no
  matching row is `query_rule_violation` and rolls back. The key is the
  assigned value compared in the column's own type, or LAST_INSERT_ID only
  when that key column is the table's AUTO_INCREMENT column; exactly one row
  must carry it. A session without strict sql_mode, a non-InnoDB table, a
  table with an INSERT trigger, a composite or unknown key, or a strict-mode
  conversion failure (1264, 1265, 1292, 1366) is `query_rule_not_evaluable`.
  information_schema shows only objects the writing user holds a privilege
  on, so trigger detection assumes the writer has its normal table
  privileges.
- ORDER BY places NULLs as PostgreSQL does: last for an ascending and first
  for a descending sort, through a leading `(expr IS NULL)` term
  (`:postgresql_null_order`). An explicit NULLS FIRST/LAST still wins, and
  per-parent collection ordering uses the same placement as its keyset
  cursor predicate. Grouped, set-operation, rollup, window and JSON orderings
  follow it too (see the Selecto changelog). This is a behaviour change: NULL
  keys move in existing queries.
- Read-only server-side cursor streams (`stream/4`, `supports?(:stream)`):
  a producer checks the connection out with `DBConnection.run/3`, issues no
  transaction control, fetches one acknowledged chunk at a time, reports the
  columns before enumeration and releases an abandoned cursor after
  `:receive_timeout` (a later read then errors instead of truncating).
- Computed-value casts and `json_text` (`render_computed_value/2`); a decimal
  cast is `DECIMAL(65, 10)` and there is no boolean cast.
- Array predicates over JSON arrays (`array_contains`, `array_overlap`,
  `array_contained`; NULL stays unknown, non-arrays never match) and ordered
  `unnest` with ordinality through `JSON_TABLE`, and json_each-style JSON
  rowsets (`:json_table_rowset`; only `$`, `.member` and `[n]` paths).
- Governed prefix lookups (`text_search` `:prefix`, `governed_lookup?`):
  normalized `word:*` text binds as one parameter and becomes `+word*` in
  BOOLEAN MODE; the rank is a field selector.
- Ordered and per-parent-limited collection JSON aggregates use
  `JSON_ARRAYAGG(... ORDER BY ... LIMIT n)` (`:json_agg_limit`). MariaDB has
  no LATERAL and no GROUPING(), so neither is advertised.
- `JSON_TABLE` array elements are their unquoted scalar text.
- `execute_write/3` refuses a write without the `Selecto.Write.Authorization`
  the governed entry point (`SelectoUpdato`) issued for exactly that command,
  batch or graph, with `:ungoverned_write` and no row changed. The raw
  implementation moved to `execute_write_unsafe/3`, for trusted tooling and
  adapter tests only.

## 0.5.0 - 2026-08-14

- Removed renderer aliases for the retired `json_extract_path`,
  `json_extract_path_text`, and `json_insert` core operations.
- Normalize the custom O'Saasy Hex metadata to `LicenseRef-O-Saasy`; the
  packaged license text and licensing terms are unchanged.
- Raised the Selecto baseline to `0.5.0` and implemented the explicit runtime,
  normalized result/error/type, and typed dialect-fragment ports.
- Unsupported PostgreSQL-shaped features now fail with structured capability
  evidence instead of inheriting core fallback SQL.
- MariaDB now owns portable datetime-format and case-insensitive comparison
  rendering and explicitly rejects unsupported timezone/epoch conversion.

## 0.2.0 - 2026-08-12

- Added versioned portable flat writes and atomic batches through MyXQL.
- Added the public Selecto transaction callback used by the advertised
  transaction capability.
- Added parameterized guarded mutations and native `ON DUPLICATE KEY UPDATE`
  upserts with physical 1/2-to-one logical affected-row normalization while
  preserving zero for a failed atomic reference guard.
- Fail closed unless the domain declares exactly one matching conflict target;
  MariaDB cannot select among multiple unique constraints in this syntax.
- Fails capability preflight for arbitrary returning and generated-key graphs
  rather than simulating unsupported semantics.
- Added opt-in live MariaDB coverage for tenant-scoped flat writes, atomic
  reference guards, insert/update/no-op upsert row counts, delete, and complete
  batch rollback.
- Normalized MyXQL command results with `columns: nil` to an empty portable
  column list instead of crashing during non-query execution.
