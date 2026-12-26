# named_migrations

Ordered SQLite migrations for Logseq Journal and Mobile app-level persistence.
The package owns a per-installation migration ledger and contains no graph
logic.

## Build and test

```sh
opam install . --deps-only --with-test
dune build @all
dune runtest --force
opam lint named_migrations.opam
```

## Example

```ocaml
open Named_migrations

type env = { log : string -> unit; legacy_default_view : bool }

let steps : env migration list =
  [
    {
      name = "journal-preference-default-view";
      run =
        (fun env ->
          if env.legacy_default_view then (
            env.log "journal-preference-default-view";
            Ok ())
          else Ok ());
    };
    {
      name = "journal-preference-timeline-density";
      run =
        (fun env ->
          env.log "journal-preference-timeline-density";
          Ok ());
    };
  ]

let cleanup path =
  List.iter
    (fun suffix ->
      if Sys.file_exists (path ^ suffix) then Sys.remove (path ^ suffix))
    [ ""; "-journal"; "-wal"; "-shm" ]

let () =
  let path = Filename.temp_file "app-migrations-" ".sqlite" in
  Sys.remove path;
  Fun.protect
    ~finally:(fun () -> cleanup path)
    (fun () ->
      let env = { log = print_endline; legacy_default_view = false } in
      let migrate () =
        match run ~path ~env steps with
        | Ok () -> ()
        | Error _ -> exit 1
      in
      migrate ();
      print_endline "second run";
      migrate ())
```

The repository contains the same program in `example/example.ml`. Run it with:

```sh
dune exec example/example.exe
```

It prints:

```text
migrated: journal-preference-timeline-density
second run
```

The first callback finds no legacy default view, so it returns `Ok ()` without
doing work. The runner records it as successful anyway. The second callback
does work and is recorded after returning `Ok ()`. The second run reads the
ledger and skips both callbacks, so it prints nothing after `second run`.

## Behavior

The ledger is one table, `migrations(name TEXT PRIMARY KEY NOT NULL)`, with
`PRAGMA user_version = 1`. A new or nonexistent database gets that ledger, and
all supplied migration callbacks run in list order. An empty first run creates
the empty ledger, so a step added later still runs. Existing version 1 ledgers
keep their old records, and only missing names run.

Each callback decides whether work is needed. Returning `Ok ()` records the
name even if the callback found nothing to do, and later runs skip it. The first
error stops execution.

Migration names are persistent ledger identities. Keep names stable across
releases. Renaming a step leaves its old record behind and makes the new name
look missing.

Each missing callback runs under a writer lock in its own `BEGIN IMMEDIATE`
transaction. The runner sets SQLite's busy timeout to 5000 ms. If another
writer holds the lock longer, the call returns `Storage_error` and can be
retried.

After a callback returns `Ok ()`, the runner records its name and checks that
the row still exists before committing the ledger transaction. If the record
cannot be inserted or does not persist, the transaction rolls back and the
callback runs again on retry. That rollback does not undo external writes made
by the callback. Finish durable external writes before returning `Ok ()`, and
make callbacks idempotent. A crash or record failure after an external write
causes that callback to run again on retry.

The ledger must have a `name` primary key using `BINARY` collation, so names
are case-sensitive and compare exactly. Incoming and legacy stored names must
be nonempty text without leading or trailing whitespace or NUL bytes. The
runner refuses nonempty unversioned databases, malformed ledger tables,
unsupported `user_version` values, invalid stored names, and ledger edits that
delete the inserted record. Pass a persistent file path, not `:memory:` or a
`file:` SQLite URI.

## Errors

`run` returns `Error` with one of four variants:

- `Invalid_name name`: a supplied migration name is empty, has leading or
trailing whitespace, or contains a NUL byte. No database is opened.
- `Duplicate_name name`: the supplied migration list repeats a name. No
database is opened.
- `Storage_error message`: the path is empty, `:memory:`, contains a NUL byte,
or uses a `file:` URI; the database cannot be opened, initialized, or
validated (including malformed or non-`BINARY` ledger tables, unsupported
`user_version`, or invalid stored names); recording completion fails or does
not persist; or SQLite reports another error such as a busy lock. Ledger
validation failures return `Storage_error` before callbacks run.
- `Migration_failed { name; message }`: the callback for `name` returned
`Error message` or raised an exception (whose printed form becomes `message`).
Earlier successful steps stay recorded, the failed step is not recorded, and
it runs again on retry.

See `lib/named_migrations.mli` for the public interface.
