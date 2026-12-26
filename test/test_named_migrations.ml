open Named_migrations

let check condition message = if not condition then failwith message

let ok = function
  | Ok () -> ()
  | Error (Storage_error s) -> failwith s
  | Error _ -> failwith "unexpected migration error"

let step name =
  {
    name;
    run =
      (fun events ->
        events := name :: !events;
        Ok ());
  }

let with_file f =
  let path = Filename.temp_file "app-migration-" ".sqlite" in
  Sys.remove path;
  Fun.protect
    ~finally:(fun () ->
      List.iter
        (fun suffix ->
          if Sys.file_exists (path ^ suffix) then Sys.remove (path ^ suffix))
        [ ""; "-journal"; "-wal"; "-shm"; ".effects"; ".legacy" ])
    (fun () -> f path)

let sql path query =
  let db = Sqlite3.db_open path in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.db_close db))
    (fun () ->
      let rows = ref [] in
      Sqlite3.Rc.check
        (Sqlite3.exec db query ~cb:(fun row _ ->
             rows := Option.get row.(0) :: !rows));
      List.rev !rows)

let names path = sql path "SELECT name FROM migrations ORDER BY name"

let append file =
  Out_channel.with_open_gen [ Open_append; Open_creat; Open_binary ] 0o600 file
    (fun oc -> output_string oc "x")

let initial path =
  let env = ref [] in
  let first = [ step "one"; step "two" ] in
  ok (run ~path ~env first);
  check (List.rev !env = [ "one"; "two" ]) "new database list order";
  check (names path = [ "one"; "two" ]) "missing initial names";
  check
    (sql path "PRAGMA user_version" = [ "1" ])
    "missing initialization marker";
  let next = first @ [ step "three" ] in
  ok (run ~path ~env next);
  ok (run ~path ~env next);
  check
    (List.rev !env = [ "one"; "two"; "three" ])
    "existing names should be skipped and new step should run once"

let populated path =
  ignore
    (sql path
       "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL); \
        INSERT INTO migrations(name) VALUES ('old-a'), ('one'); \
        PRAGMA user_version = 1");
  let env = ref [] in
  let steps = [ step "one"; step "new"; step "old-b" ] in
  ok (run ~path ~env steps);
  check
    (List.rev !env = [ "new"; "old-b" ])
    "populated ledger skipped recorded and ran missing names in order";
  check
    (names path = [ "new"; "old-a"; "old-b"; "one" ])
    "populated ledger changed old names";
  check (sql path "PRAGMA user_version" = [ "1" ]) "changed ledger version"

let noop path =
  let source = path ^ ".legacy" in
  let calls = ref 0 in
  let conditional =
    {
      name = "conditional";
      run =
        (fun () ->
          incr calls;
          if Sys.file_exists source then (
            append source;
            Ok ())
          else Ok ());
    }
  in
  ok (run ~path ~env:() [ conditional ]);
  check
    (!calls = 1 && names path = [ "conditional" ])
    "successful no-op was not invoked once or recorded";
  check (not (Sys.file_exists source)) "no-op created a legacy effect";
  Out_channel.with_open_bin source (fun oc -> output_string oc "legacy");
  ok (run ~path ~env:() [ conditional ]);
  check (!calls = 1) "recorded no-op re-ran after source appeared";
  check
    (In_channel.with_open_bin source In_channel.input_all = "legacy")
    "recorded no-op was not skipped after source appeared"

let empty_added path =
  ok (run ~path ~env:() []);
  check (names path = []) "empty run recorded names";
  check
    (sql path "PRAGMA user_version" = [ "1" ])
    "empty run lost ledger initialization";
  let env = ref [] in
  ok (run ~path ~env [ step "later" ]);
  check (List.rev !env = [ "later" ]) "empty ledger lost added step";
  check (names path = [ "later" ]) "added step was not recorded"

let retry raises path =
  let env = ref [] in
  let bad =
    {
      name = "b";
      run = (fun _ -> if raises then failwith "boom" else Error "retry");
    }
  in
  (match run ~path ~env [ step "a"; bad; step "c" ] with
  | Error (Migration_failed { name = "b"; _ }) -> ()
  | _ -> failwith "expected failure for b");
  check (!env = [ "a" ] && names path = [ "a" ]) "partial progress";
  ok (run ~path ~env [ step "a"; step "b"; step "c" ]);
  check (List.rev !env = [ "a"; "b"; "c" ]) "retry only missing steps"

let invalid path =
  let call names =
    run ~path ~env:(ref []) (List.map step names)
  in
  check (call [ "a"; "a" ] = Error (Duplicate_name "a")) "duplicate";
  check (call [ "a"; " " ] = Error (Invalid_name " ")) "blank name";
  check (not (Sys.file_exists path)) "invalid registry touched disk"

let uri path =
  let env = ref [] in
  List.iter
    (fun uri_path ->
      match run ~path:uri_path ~env [ step "a" ] with
      | Error (Storage_error _) -> ()
      | _ -> failwith ("expected URI path storage error: " ^ uri_path))
    [ "file::memory:?cache=shared"; "file:ledger?mode=memory"; "file:" ^ path ];
  check (!env = []) "URI path ran a callback";
  check (not (Sys.file_exists path)) "URI path touched disk"

let case_sensitive path =
  let env = ref [] in
  let steps = [ step "Save"; step "save" ] in
  ok (run ~path ~env steps);
  check (List.rev !env = [ "Save"; "save" ]) "case-sensitive names collided";
  check
    (names path = [ "Save"; "save" ])
    "case-sensitive names not stored distinctly";
  ok (run ~path ~env steps);
  check
    (List.rev !env = [ "Save"; "save" ])
    "case-sensitive recorded names ran again"

let non_binary_collation path =
  let schemas =
    [
      "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL COLLATE \
       NOCASE); INSERT INTO migrations(name) VALUES ('old'); PRAGMA \
       user_version=1";
      "CREATE TABLE migrations (name TEXT NOT NULL, PRIMARY KEY(name COLLATE \
       RTRIM)); INSERT INTO migrations(name) VALUES ('old'); PRAGMA \
       user_version=1";
    ]
  in
  List.iter
    (fun setup ->
      ignore (sql path ("DROP TABLE IF EXISTS migrations; " ^ setup));
      let env = ref [] in
      (match run ~path ~env [ step "Save"; step "save" ] with
      | Error (Storage_error _) -> ()
      | _ -> failwith "expected non-BINARY collation storage error");
      check (!env = []) "non-BINARY ledger ran a callback";
      check (names path = [ "old" ]) "non-BINARY ledger changed")
    schemas

let column_nocase_binary_pk path =
  ignore
    (sql path
       "CREATE TABLE migrations (name TEXT NOT NULL COLLATE NOCASE, \
        PRIMARY KEY(name COLLATE BINARY)); PRAGMA user_version=1");
  let env = ref [] in
  let steps = [ step "Save"; step "save" ] in
  ok (run ~path ~env steps);
  check
    (List.rev !env = [ "Save"; "save" ])
    "NOCASE column skipped distinct case";
  check
    (names path = [ "Save"; "save" ])
    "NOCASE column lost distinct case";
  ok (run ~path ~env steps);
  check
    (List.rev !env = [ "Save"; "save" ])
    "NOCASE column recorded names ran again"

let after_insert_delete path =
  ok (run ~path ~env:() []);
  ignore
    (sql path
       "CREATE TRIGGER omit AFTER INSERT ON migrations BEGIN DELETE FROM \
        migrations WHERE name=NEW.name; END");
  let env = ref [] in
  let call () = run ~path ~env [ step "a" ] in
  (match call () with
  | Error (Storage_error _) -> ()
  | _ -> failwith "expected deleted record storage error");
  check
    (List.rev !env = [ "a" ] && names path = [])
    "AFTER INSERT deletion recorded or skipped callback";
  (match call () with
  | Error (Storage_error _) -> ()
  | _ -> failwith "expected persistent deleted record storage error");
  check
    (List.rev !env = [ "a"; "a" ] && names path = [])
    "AFTER INSERT deletion retry ran wrong callbacks";
  ignore (sql path "DROP TRIGGER omit");
  ok (call ());
  check
    (List.rev !env = [ "a"; "a"; "a" ] && names path = [ "a" ])
    "missing retry after AFTER INSERT deletion"

let legacy_invalid_names path =
  let reject row =
    ignore
      (sql path
         ("DROP TABLE IF EXISTS migrations; CREATE TABLE migrations \
           (name TEXT PRIMARY KEY NOT NULL); PRAGMA user_version=1; INSERT \
           INTO migrations(name) VALUES ("
        ^ row ^ ")"));
    let env = ref [] in
    (match run ~path ~env [ step "a" ] with
    | Error (Storage_error _) -> ()
    | _ -> failwith ("expected invalid stored name storage error: " ^ row));
    check (!env = []) ("invalid stored name ran callback: " ^ row);
    check
      (List.length (names path) = 1)
      ("invalid stored name changed ledger: " ^ row)
  in
  reject "'a'||char(0)||'b'";
  reject "''";
  reject "' a'";
  reject "'a '";
  reject "CAST('a' AS BLOB)"

let basic () =
  List.iter
    (fun test -> with_file test)
    [
      initial;
      populated;
      noop;
      empty_added;
      retry false;
      retry true;
      invalid;
      uri;
      case_sensitive;
      non_binary_collation;
      column_nocase_binary_pk;
      after_insert_delete;
      legacy_invalid_names;
    ]

let storage_failure path =
  let env = ref [] in
  let call () = run ~path ~env [ step "effect" ] in
  let expect_error () =
    match call () with
    | Error (Storage_error _) -> ()
    | _ -> failwith "expected storage error"
  in
  ok (run ~path ~env []);
  ignore
    (sql path
       "CREATE TRIGGER reject BEFORE INSERT ON migrations BEGIN SELECT \
        RAISE(ABORT, 'full'); END");
  expect_error ();
  check (!env = [ "effect" ] && names path = []) "failed record after effect";
  ignore (sql path "DROP TRIGGER reject");
  ok (call ());
  check (!env = [ "effect"; "effect" ]) "missing retry after record failure";
  let ignored =
    {
      name = "ignored";
      run =
        (fun events ->
          events := "ignored" :: !events;
          Ok ());
    }
  in
  let call_ignored () = run ~path ~env [ ignored ] in
  ignore
    (sql path
       "CREATE TRIGGER ignore BEFORE INSERT ON migrations BEGIN SELECT \
        RAISE(IGNORE); END");
  (match call_ignored () with
  | Error (Storage_error _) -> ()
  | _ -> failwith "expected ignored record storage error");
  check
    (!env = [ "ignored"; "effect"; "effect" ] && names path = [ "effect" ])
    "ignored record after effect";
  ignore (sql path "DROP TRIGGER ignore");
  ok (call_ignored ());
  check
    ( !env = [ "ignored"; "ignored"; "effect"; "effect" ]
    && names path = [ "effect"; "ignored" ] )
    "missing retry after ignored record";
  ignore (sql path "PRAGMA user_version=2");
  expect_error ();
  ignore (sql path "PRAGMA user_version=1; DROP TABLE migrations");
  expect_error ();
  ignore
    (sql path
       "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL, extra TEXT)");
  expect_error ();
  ignore
    (sql path
       "DROP TABLE migrations; PRAGMA user_version=0; CREATE TABLE other (id \
        INTEGER)");
  expect_error ();
  Out_channel.with_open_bin path (fun oc -> output_string oc "broken database");
  expect_error ()

let child mode path =
  let exe = Sys.executable_name in
  Unix.create_process exe [| exe; mode; path |] Unix.stdin Unix.stdout
    Unix.stderr

let wait pid status =
  let actual = snd (Unix.waitpid [] pid) in
  if actual <> status then
    failwith
      (match actual with
      | Unix.WEXITED n -> Printf.sprintf "exit %d" n
      | Unix.WSIGNALED n | Unix.WSTOPPED n -> Printf.sprintf "signal %d" n)

let recover path crash =
  let file = path ^ ".effects" in
  let callback () =
    if not (Sys.file_exists file) then append file;
    if crash then (
      Unix.kill (Unix.getpid ()) Sys.sigkill;
      Unix.sleep 1);
    Ok ()
  in
  ok
    (run ~path ~env:()
       [ { name = "recover"; run = callback } ])

let interruption path =
  let file = path ^ ".effects" in
  wait (child "interrupt" path) (Unix.WSIGNALED Sys.sigkill);
  check (names path = []) "interrupted callback recorded";
  check (Sys.file_exists file) "missing pre-crash effect";
  recover path false;
  check (names path = [ "recover" ] && (Unix.stat file).st_size = 1) "recovery"

let race path =
  let file = path ^ ".effects" in
  let callback () =
    append file;
    Unix.sleepf 0.15;
    Ok ()
  in
  ok
    (run ~path ~env:()
       [ { name = "race"; run = callback } ])

let concurrency path =
  let file = path ^ ".effects" in
  let first = child "race" path in
  let second = child "race" path in
  wait first (Unix.WEXITED 0);
  wait second (Unix.WEXITED 0);
  check
    (names path = [ "race" ] && (Unix.stat file).st_size = 1)
    "concurrent execution"

let () =
  match Sys.argv with
  | [| _; "race"; path |] -> race path
  | [| _; "interrupt"; path |] -> recover path true
  | _ ->
      basic ();
      List.iter with_file [ storage_failure; interruption; concurrency ]
