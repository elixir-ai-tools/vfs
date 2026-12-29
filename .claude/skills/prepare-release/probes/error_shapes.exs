# Stable: the kind, path, mount and default message of the common failures.
fs = Probe.fs(%{"/dir/a.txt" => "a"})

Probe.result(
  missing_read: VFS.read_file(fs, "/missing"),
  read_directory: VFS.read_file(fs, "/dir"),
  readdir_file: VFS.readdir(fs, "/dir/a.txt"),
  mkdir_existing: VFS.mkdir(fs, "/dir"),
  rm_missing: VFS.rm(fs, "/missing"),
  rm_directory: VFS.rm(fs, "/dir"),
  no_mount: VFS.read_file(VFS.new(), "/anything")
)
