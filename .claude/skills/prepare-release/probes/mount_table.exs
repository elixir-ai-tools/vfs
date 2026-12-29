# Stable: longest-prefix routing, a synthetic parent directory, and the
# error path rewritten into the caller's namespace.
fs =
  VFS.new()
  |> VFS.mount("/", VFS.Memory.new(%{"/top.txt" => "top"}))
  |> VFS.mount("/a/b", VFS.Memory.new(%{"/inner.txt" => "inner"}))

Probe.result(
  root: VFS.readdir(fs, "/"),
  synthetic: VFS.readdir(fs, "/a"),
  inner: VFS.read_file(fs, "/a/b/inner.txt"),
  inner_missing: VFS.read_file(fs, "/a/b/missing"),
  capabilities: VFS.capabilities(fs)
)
