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
error stops execution and returns `Migration_failed`.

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

The runner refuses nonempty unversioned databases, malformed ledger tables, and
unsupported `user_version` values. Pass a persistent file path, not `:memory:`.

See `lib/named_migrations.mli` for the public interface.
