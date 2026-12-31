# Manual RBE fixture. Keep the warehouse and its Java runtime inside this test action.
ExUnit.start(trace: true)
{:ok, _} = Application.ensure_all_started(:myxql)

System.put_env(%{
  "SERVICERADAR_TEST_STARROCKS_HOST" => "127.0.0.1",
  "SERVICERADAR_TEST_STARROCKS_PORT" => "9030",
  "SERVICERADAR_TEST_STARROCKS_HTTP" => "http://127.0.0.1:8030",
  "SERVICERADAR_TEST_STARROCKS_USER" => "root",
  "SERVICERADAR_TEST_STARROCKS_PASSWORD" => ""
})

root = System.fetch_env!("TEST_TMPDIR")
home = Path.join(root, "data/deploy/starrocks")

inputs =
  Path.join([
    System.fetch_env!("TEST_SRCDIR"),
    System.fetch_env!("TEST_WORKSPACE"),
    "elixir/serviceradar_core"
  ])

{_, 0} = System.cmd("tar", ["xf", Path.join(inputs, "snmp_starrocks.tar"), "-C", root])

# The Ubuntu JDK's configuration links point to the image's /etc.
java = Path.join(root, "usr/lib/jvm/java-17-openjdk-amd64")

for path <- Path.wildcard(Path.join(java, "**/*")),
    {:ok, "/etc/java-17-openjdk/" <> _ = target} <- [File.read_link(path)] do
  File.rm!(path)
  File.ln_s!(root <> target, path)
end

start = """
sed -i 's/-Xmx8192m/-Xmx1536m -XX:ActiveProcessorCount=4/' fe/conf/fe.conf
for node in fe be; do
  echo 'priority_networks = 127.0.0.1/32' >> "$node/conf/$node.conf"
done
fe/bin/start_fe.sh --daemon
be/bin/start_be.sh --daemon

sql() { "$TEST_TMPDIR/usr/bin/mysql" -h127.0.0.1 -P9030 -uroot -E -e "$1"; }
for i in {1..60}; do
  if sql 'SELECT 1' 2>/dev/null; then break; fi
  sleep 1
done
sql 'ALTER SYSTEM ADD BACKEND "127.0.0.1:9050"'
for i in {1..60}; do
  if sql 'SHOW BACKENDS' | grep -Eqi "^[[:space:]]*Alive: true$"; then exit 0; fi
  sleep 1
done
echo 'StarRocks backend did not become ready' >&2
exit 1
"""

stop = fn ->
  for node <- ["be", "fe"] do
    System.cmd("#{home}/#{node}/bin/stop_#{node}.sh", [], cd: home, into: IO.stream())
  end
end

try do
  env = [{"JAVA_HOME", java}, {"LD_LIBRARY_PATH", "#{java}/lib/server:#{home}/be/lib"}]
  {_, 0} = System.cmd("bash", ["-ec", start], cd: home, env: env, into: IO.stream())
  Code.require_file("test/external/snmp_community_scrub_live_test.exs", inputs)
  ExUnit.after_suite(fn _ -> [{_, 0}, {_, 0}] = stop.() end)
catch
  kind, reason ->
    stop.()
    :erlang.raise(kind, reason, __STACKTRACE__)
end
