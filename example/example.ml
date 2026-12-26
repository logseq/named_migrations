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
