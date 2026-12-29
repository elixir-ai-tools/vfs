# Stable: the events one successful and one failed read emit, in order,
# with their measurement and metadata keys.
fs = Probe.fs(%{"/a.txt" => "a"})

Probe.events(fn ->
  [VFS.read_file(fs, "/a.txt"), VFS.read_file(fs, "/missing")]
end)
