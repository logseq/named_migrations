type 'env migration = { name : string; run : 'env -> (unit, string) result }

type error =
  | Invalid_name of string
  | Duplicate_name of string
  | Storage_error of string
  | Migration_failed of { name : string; message : string }

module Names = Set.Make (String)
module Db = Sqlite3

exception Stop of error

let stop error = raise (Stop error)
let storage message = stop (Storage_error message)

let valid_name name =
  name <> "" && String.trim name = name && not (String.contains name '\000')

let validate migrations =
  ignore
    (List.fold_left
       (fun seen { name; _ } ->
         if not (valid_name name) then stop (Invalid_name name);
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

let recorded db name =
  statement db "SELECT 1 FROM migrations WHERE name = ? COLLATE BINARY"
    (fun stmt ->
      check db (Db.bind_text stmt 1 name);
      match Db.step stmt with
      | Db.Rc.ROW -> true
      | Db.Rc.DONE -> false
      | _ -> storage (Db.errmsg db))

let record db name =
  statement db "INSERT INTO migrations(name) VALUES (?)" (fun stmt ->
      check db (Db.bind_text stmt 1 name);
      match Db.step stmt with
      | Db.Rc.DONE ->
          if Db.changes db <> 1 then
            storage "Migration record was not inserted"
      | _ -> storage (Db.errmsg db));
  if not (recorded db name) then storage "Migration record was not inserted"

let version db =
  match scalar db "PRAGMA user_version" with
  | (0 | 1) as v -> v
  | v -> storage (Printf.sprintf "Unsupported ledger version %d" v)

let initialize db =
  if version db = 0 then
    transaction db (fun () ->
        if version db = 0 then (
          if scalar db "SELECT count(*) FROM sqlite_master" <> 0 then
            storage "Refusing to initialize a nonempty unversioned database";
          exec db "CREATE TABLE migrations (name TEXT PRIMARY KEY NOT NULL)";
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
    || scalar db
         {| SELECT count(*) FROM pragma_index_list('migrations') AS il
            JOIN pragma_index_xinfo(il.name) AS ix
            WHERE il.origin = 'pk' AND ix.key = 1
              AND ix.name = 'name' AND ix.coll = 'BINARY' |}
       <> 1
  then storage "Invalid migrations table";
  let names = ref Names.empty in
  statement db "SELECT name FROM migrations" (fun stmt ->
      let rec loop () =
        match Db.step stmt with
        | Db.Rc.ROW ->
            let name =
              match Db.column stmt 0 with
              | Db.Data.TEXT name -> name
              | _ -> storage "Invalid migration name in ledger"
            in
            if not (valid_name name) then
              storage "Invalid migration name in ledger";
            names := Names.add name !names;
            loop ()
        | Db.Rc.DONE -> ()
        | _ -> storage (Db.errmsg db)
      in
      loop ());
  !names

let run_one db env { name; run } =
  transaction db (fun () ->
      (* Another process may have committed since the initial read. *)
      if not (recorded db name) then
        let result = try run env with exn -> Error (Printexc.to_string exn) in
        match result with
        | Ok () -> record db name
        | Error message -> stop (Migration_failed { name; message }))

let run ~path ~env migrations =
  try
    validate migrations;
    if
      path = "" || path = ":memory:" || String.contains path '\000'
      || String.starts_with ~prefix:"file:" path
    then storage "Expected a persistent ledger path";
    let db = Db.db_open path in
    Fun.protect
      ~finally:(fun () -> ignore (Db.db_close db))
      (fun () ->
        Db.busy_timeout db 5000;
        initialize db;
        let done_names = completed db in
        List.iter
          (fun m -> if not (Names.mem m.name done_names) then run_one db env m)
          migrations);
    Ok ()
  with
  | Stop error -> Error error
  | Db.Error message | Db.SqliteError message | Db.InternalError message ->
      Error (Storage_error message)
