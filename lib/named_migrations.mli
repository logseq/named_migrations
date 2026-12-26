(** Ordered app-level migrations for Logseq Journal and Mobile persistence.
    Each installation owns one [migration.sqlite] with one ledger table,
    [migrations(name TEXT PRIMARY KEY NOT NULL)], and [PRAGMA user_version = 1]. *)

type 'env migration = { name : string; run : 'env -> (unit, string) result }

type error =
  | Invalid_name of string
  | Duplicate_name of string
  | Storage_error of string
  | Migration_failed of { name : string; message : string }

val run :
  path:string ->
  env:'env ->
  'env migration list ->
  (unit, error) result
(** [run ~path ~env migrations] uses a dedicated SQLite file in an existing
    directory. It creates the version 1 ledger when needed, then executes
    callbacks for missing names in list order, including on a new database.

    Each callback decides whether work is needed. Returning [Ok ()] records its
    name even when it did no work, and later runs skip it. Each callback runs
    under a writer lock. It must be idempotent, avoid re-entering this runner
    and finish durable writes before returning [Ok ()]. Writes outside the
    ledger can survive a failure to record completion. The first error stops
    execution. Retry with the same ordered list. *)
