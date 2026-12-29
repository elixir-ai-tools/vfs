# Stable: a write is read back, and the directory listing and stat agree.
fs = Probe.fs(%{"/dir/a.txt" => "a"})
{:ok, fs} = VFS.write_file(fs, "/dir/b.txt", "bytes\n")

Probe.result([
  VFS.read_file(fs, "/dir/b.txt"),
  VFS.readdir(fs, "/dir"),
  VFS.stat(fs, "/dir/b.txt"),
  VFS.exists?(fs, "/dir/missing"),
  VFS.walk(fs, "/")
])
