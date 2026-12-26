(** Ordered app-level migrations for Logseq Journal and Mobile persistence.
    Each installation owns one [migration.sqlite] with one ledger table,
    [migrations(name TEXT PRIMARY KEY NOT NULL)], and [PRAGMA user_version = 1]. *)

type install_state = Fresh | Existing | Unknown
type 'env migration = { name : string; run : 'env -> (unit, string) result }

type error =
  | Invalid_name of string
  | Duplicate_name of string
  | Storage_error of string
  | Detection_failed of string
  | Migration_failed of { name : string; message : string }

val run :
  path:string ->
  env:'env ->
  detect_install:(unit -> install_state) ->
  'env migration list ->
  (unit, error) result
(** [run ~path ~env ~detect_install migrations] uses a dedicated SQLite file in
    an existing directory. Detection runs only during initialization, after
    SQLite opens the file. Detection runs under the writer lock before the
    ledger table exists. Ignore the ledger in install detection. [Fresh]
    records all supplied names without invoking their callbacks. [Existing] and
    [Unknown] execute missing callbacks in list order.

    Each callback runs under a writer lock. It must be idempotent, avoid
    re-entering this runner and finish durable writes before returning [Ok ()].
    Writes outside the ledger can survive a failure to record completion. The
    first error stops execution. Retry with the same ordered list. *)
