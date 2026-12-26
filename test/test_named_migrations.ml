open Named_migrations

let check condition message = if not condition then failwith message

let ok = function
  | Ok () -> ()
  | Error (Storage_error s) -> failwith s
  | Error _ -> failwith "unexpected migration error"

let existing () = Existing
let unexpected () = failwith "unexpected detection"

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
        [ ""; "-journal"; "-wal"; "-shm"; ".effects" ])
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

let fresh path =
  let env = ref [] in
  let first = [ step "one"; step "two" ] in
  ok (run ~path ~env ~detect_install:(fun () -> Fresh) first);
  check (!env = []) "fresh install ran historical callbacks";
  check (names path = [ "one"; "two" ]) "missing baseline names";
  check
    (sql path "PRAGMA user_version" = [ "1" ])
    "missing initialization marker";
  let next = first @ [ step "three" ] in
  ok (run ~path ~env ~detect_install:unexpected next);
  ok (run ~path ~env ~detect_install:unexpected next);
  check (!env = [ "three" ]) "new step should run once"

let upgrade initial path =
  let env = ref [] in
  let steps = [ step "z"; step "a"; step "don't-repeat" ] in
  ok (run ~path ~env ~detect_install:(fun () -> initial) steps);
  check (List.rev !env = [ "z"; "a"; "don't-repeat" ]) "upgrade order";
  ok (run ~path ~env ~detect_install:unexpected [ step "a" ]);
  check (List.length (names path) = 3) "unknown names discarded"

let retry raises path =
  let env = ref [] in
  let bad =
    {
      name = "b";
      run = (fun _ -> if raises then failwith "boom" else Error "retry");
    }
  in
  (match
     run ~path ~env ~detect_install:existing [ step "a"; bad; step "c" ]
   with
  | Error (Migration_failed { name = "b"; _ }) -> ()
  | _ -> failwith "expected failure for b");
  check (!env = [ "a" ] && names path = [ "a" ]) "partial progress";
  ok
    (run ~path ~env ~detect_install:unexpected [ step "a"; step "b"; step "c" ]);
  check (List.rev !env = [ "a"; "b"; "c" ]) "retry only missing steps"

let invalid path =
  let call names =
    run ~path ~env:(ref []) ~detect_install:unexpected (List.map step names)
  in
  check (call [ "a"; "a" ] = Error (Duplicate_name "a")) "duplicate";
  check (call [ "a"; " " ] = Error (Invalid_name " ")) "blank name";
  check (not (Sys.file_exists path)) "invalid registry touched disk"

let detection path =
  (match run ~path ~env:() ~detect_install:unexpected [] with
  | Error (Detection_failed _) -> ()
  | _ -> failwith "detector exception");
  check (sql path "PRAGMA user_version" = [ "0" ]) "failed initialization";
  ok (run ~path ~env:() ~detect_install:existing []);
  let env = ref [] in
  ok (run ~path ~env ~detect_install:unexpected [ step "later" ]);
  check (!env = [ "later" ]) "empty registry lost initialization"

let basic () =
  List.iter
    (fun test -> with_file test)
    [
      fresh;
      upgrade Existing;
      upgrade Unknown;
      retry false;
      retry true;
      invalid;
      detection;
    ]

let storage_failure path =
  let env = ref [] in
  let call () = run ~path ~env ~detect_install:existing [ step "effect" ] in
  let expect_error () =
    match call () with
    | Error (Storage_error _) -> ()
    | _ -> failwith "expected storage error"
  in
  ok (run ~path ~env ~detect_install:existing []);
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
  let call_ignored () =
    run ~path ~env ~detect_install:existing [ ignored ]
  in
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

let append file =
  Out_channel.with_open_gen [ Open_append; Open_creat; Open_binary ] 0o600 file
    (fun oc -> output_string oc "x")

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
    (run ~path ~env:() ~detect_install:existing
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
    (run ~path ~env:() ~detect_install:existing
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
