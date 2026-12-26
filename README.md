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

let log message = print_endline ("migrated: " ^ message)

let steps : (string -> unit) migration list =
  [
    {
      name = "journal-preference-default-view";
      run =
        (fun log ->
          log "journal-preference-default-view";
          Ok ());
    };
    {
      name = "journal-preference-timeline-density";
      run =
        (fun log ->
          log "journal-preference-timeline-density";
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
      let migrate () =
        match run ~path ~env:log ~detect_install:(fun () -> Existing) steps with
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
migrated: journal-preference-default-view
migrated: journal-preference-timeline-density
second run
```

The first run records both names in the ledger after their callbacks succeed.
The second run uses the same file, reads the ledger, and skips both callbacks.

## Behavior

The ledger is one table, `migrations(name TEXT PRIMARY KEY NOT NULL)`, with
`PRAGMA user_version = 1`.

`Fresh` records every supplied migration name in one transaction without
calling the callbacks. Choose `Fresh` only when detection has confirmed that
the installation already has the current defaults and schema for every supplied
name. An older installation misclassified as `Fresh` skips its missing
callbacks. Use `Unknown` when detection cannot confirm the installation state.
`Existing` and `Unknown` create the ledger when needed, then run missing
callbacks in list order. The first error stops execution and returns
`Migration_failed`.

Migration names are persistent ledger identities. Keep names stable across
releases. Renaming a step leaves its old record behind and makes the new name
look missing.

Each missing callback runs under a writer lock in its own `BEGIN IMMEDIATE`
transaction. The runner sets SQLite's busy timeout to 5000 ms. If another
writer holds the lock longer, the call returns `Storage_error` and can be
retried.

After a callback returns `Ok ()`, the runner records its name and commits the
ledger transaction. That commit does not roll back external writes made by the
callback. Finish durable external writes before returning `Ok ()`, and make
callbacks idempotent. A crash or record failure after an external write causes
that callback to run again on retry.

Detection runs once while initializing an unversioned ledger. An exception from
the detector returns `Detection_failed` and leaves the ledger uninitialized.
The runner refuses nonempty unversioned databases, malformed ledger tables, and
unsupported `user_version` values. Pass a persistent file path, not
`:memory:`.

See `lib/named_migrations.mli` for the public interface.
