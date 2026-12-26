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
