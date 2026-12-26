type install_state = Fresh | Existing | Unknown
type 'env migration = { name : string; run : 'env -> (unit, string) result }

type error =
  | Invalid_name of string
  | Duplicate_name of string
  | Storage_error of string
  | Detection_failed of string
  | Migration_failed of { name : string; message : string }

module Names = Set.Make (String)
module Db = Sqlite3

exception Stop of error

let stop error = raise (Stop error)
let storage message = stop (Storage_error message)

let validate migrations =
  ignore
    (List.fold_left
       (fun seen { name; _ } ->
         if name = "" || String.trim name <> name || String.contains name '\000'
         then stop (Invalid_name name);
         if Names.mem name seen then stop (Duplicate_name name);
         Names.add name seen)
       Names.empty migrations)

let check db rc = if not (Db.Rc.is_success rc) then storage (Db.errmsg db)
let exec db sql = check db (Db.exec db sql)

let statement db sql f =
  let stmt = Db.prepare db sql in
  Fun.protect ~finally:(fun () -> ignore (Db.finalize stmt)) (fun () -> f stmt)

let scalar db sql =
  statement db sql (fun stmt ->
      match Db.step stmt with
      | Db.Rc.ROW -> Db.column_int stmt 0
      | _ -> storage (Db.errmsg db))

let transaction db f =
  exec db "BEGIN IMMEDIATE";
  try
    f ();
    exec db "COMMIT"
  with exn ->
    ignore (Db.exec db "ROLLBACK");
    raise exn

let record db name =
  statement db "INSERT INTO migrations(name) VALUES (?)" (fun stmt ->
      check db (Db.bind_text stmt 1 name);
      match Db.step stmt with
      | Db.Rc.DONE ->
          if Db.changes db <> 1 then
            storage "Migration record was not inserted"
      | _ -> storage (Db.errmsg db))

let recorded db name =
  statement db "SELECT 1 FROM migrations WHERE name = ?" (fun stmt ->
      check db (Db.bind_text stmt 1 name);
      match Db.step stmt with
      | Db.Rc.ROW -> true
      | Db.Rc.DONE -> false
      | _ -> storage (Db.errmsg db))

let version db =
  match scalar db "PRAGMA user_version" with
  | (0 | 1) as v -> v
  | v -> storage (Printf.sprintf "Unsupported ledger version %d" v)

let initialize db detect_install migrations =
  if version db = 0 then
    transaction db (fun () ->
        if version db = 0 then (
          if scalar db "SELECT count(*) FROM sqlite_master" <> 0 then
            storage "Refusing to initialize a nonempty unversioned database";
          let state =
            try detect_install ()
            with exn -> stop (Detection_failed (Printexc.to_string exn))
          in
          exec db "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL)";
          (match state with
          | Fresh -> List.iter (fun m -> record db m.name) migrations
          | Existing | Unknown -> ());
          exec db "PRAGMA user_version = 1"))

let completed db =
  let columns = "pragma_table_info('migrations')" in
  if
    scalar db
      "SELECT count(*) FROM sqlite_master WHERE type='table' AND \
       name='migrations'"
    <> 1
    || scalar db ("SELECT count(*) FROM " ^ columns) <> 1
    || scalar db
         ("SELECT count(*) FROM " ^ columns
        ^ {| WHERE name='name' AND upper(type)='TEXT' AND pk=1 AND "notnull"=1|})
       <> 1
  then storage "Invalid migrations table";
  let names = ref Names.empty in
  check db
    (Db.exec db "SELECT name FROM migrations" ~cb:(fun row _ ->
         names := Names.add (Option.get row.(0)) !names));
  !names

let run_one db env { name; run } =
  transaction db (fun () ->
      (* Another process may have committed since the initial read. *)
      if not (recorded db name) then
        let result = try run env with exn -> Error (Printexc.to_string exn) in
        match result with
        | Ok () -> record db name
        | Error message -> stop (Migration_failed { name; message }))

let run ~path ~env ~detect_install migrations =
  try
    validate migrations;
    if path = "" || path = ":memory:" || String.contains path '\000' then
      storage "Expected a persistent ledger path";
    let db = Db.db_open path in
    Fun.protect
      ~finally:(fun () -> ignore (Db.db_close db))
      (fun () ->
        Db.busy_timeout db 5000;
        initialize db detect_install migrations;
        let done_names = completed db in
        List.iter
          (fun m -> if not (Names.mem m.name done_names) then run_one db env m)
          migrations);
    Ok ()
  with
  | Stop error -> Error error
  | Db.Error message | Db.SqliteError message | Db.InternalError message ->
      Error (Storage_error message)
