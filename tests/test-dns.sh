#!/usr/bin/env bash
set -eu

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/clash-dns-test.XXXXXX")
cleanup(){
  local result=$?
  if [ "$result" -ne 0 ];then
    cat "$TEST_ROOT/output" "$TEST_ROOT/errors" "$TEST_ROOT/curl-errors" 2>/dev/null || true
  fi
  rm -rf "$TEST_ROOT"
  exit "$result"
}
trap cleanup EXIT INT TERM
APP_DIR="$TEST_ROOT/app"
BIN_DIR="$TEST_ROOT/bin"
mkdir -p "$APP_DIR/profiles" "$BIN_DIR"

cat >"$APP_DIR/profiles.yaml" <<'EOF'
current: main
items:
- uid: script-main
  type: script
  file: main.js
- uid: main
  type: remote
  name: DNS 测试订阅
  file: main.yaml
  option:
    script: script-main
EOF
printf 'function main(config, profileName) { return config; }\n' >"$APP_DIR/profiles/main.js"
printf '{}\n' >"$APP_DIR/config.yaml"
cat >"$APP_DIR/profiles/main.yaml" <<'EOF'
dns:
  enable: true
  listen: 127.0.0.1:7874
  proxy-server-nameserver:
  - udp://127.0.0.1:7874
  nameserver:
  - https://one.example.test:8443/dns-query/private-route
  - https://two.example.test:8443/dns-query/private-route
  - tcp://127.0.0.1:5353
proxies:
- {name: 官网地址, server: placeholder.example, port: 80, note: bad:yaml}
- {name: 节点一, server: entry.example.test, port: 9051}
- {name: 节点二, server: entry.example.test, port: 7001}
proxy-groups: []
EOF
# 运行配置的节点已被锁定，仍应使用原始订阅的域名发现候选。
sed '/^proxies:/,$d' "$APP_DIR/profiles/main.yaml" >"$APP_DIR/clash-verge.yaml"
cat >>"$APP_DIR/clash-verge.yaml" <<'EOF'
proxies:
- name: 节点一
  server: 192.0.2.10
  port: 9051
EOF

cat >"$BIN_DIR/dig" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" NS "*) printf 'ns.example.test.\n';;
  *"@127.0.0.1 -p 7874"*) printf '203.0.113.11\n';;
  *"@127.0.0.1 -p 5353"*"+tcp"*) printf '203.0.113.12\n';;
  *) printf '192.0.2.10\n';;
esac
EOF
cat >"$BIN_DIR/dscacheutil" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$BIN_DIR/nc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${CLASH_TEST_NC_LOG:?}"
case " $* " in *192.0.2.10*) exit 1;;*) exit 0;;esac
EOF
cat >"$BIN_DIR/curl" <<'RUBY'
#!/usr/bin/ruby --disable-gems
require "resolv"
STDERR.reopen(ENV.fetch("CLASH_TEST_CURL_ERRORS"), "a")
url = ARGV.last
second_upstream = url.include?("two.example.test") || url.include?("/second-private-route")
abort "诊断不应执行写操作" if ARGV.include?("PUT") || ARGV.include?("PATCH")
abort "DoH 必须使用 DNS 报文 POST" unless ARGV.any? { |arg| arg.include?("application/dns-message") } && ARGV.include?("--data-binary")
abort "DoH 请求必须有超时限制" unless ARGV.include?("--max-time")
query = Resolv::DNS::Message.decode(STDIN.read)
name, type = query.question.first
abort "必须查询原始订阅入口" unless ["entry.example.test", "alias.example.test"].include?(name.to_s)
abort "必须查询 A 记录" unless type == Resolv::DNS::Resource::IN::A
File.open(ENV.fetch("CLASH_TEST_DOH_LOG"), "a") { |f| f.puts "#{url}\t#{name}" }
if second_upstream
  exit 22 if ENV["CLASH_TEST_DOH_FAILURE"] == "http"
  if ENV["CLASH_TEST_DOH_FAILURE"] == "malformed"
    print "不是 DNS 报文"; exit 0
  end
end
reply = Resolv::DNS::Message.new(query.id); reply.qr = 1; reply.ra = 1
reply.add_question(name, type)
if name.to_s == "entry.example.test"
  reply.add_answer(name, 10, Resolv::DNS::Resource::IN::CNAME.new(Resolv::DNS::Name.create("alias.example.test")))
end
if second_upstream || name.to_s == "alias.example.test"
  reply.add_answer("alias.example.test", 60, Resolv::DNS::Resource::IN::A.new("203.0.113.20"))
  if second_upstream
    reply.add_answer("alias.example.test", 60, Resolv::DNS::Resource::IN::A.new("203.0.113.21"))
  end
end
# 无关 A 记录不能混入候选列表。
reply.add_answer("unrelated.example.test", 60, Resolv::DNS::Resource::IN::A.new("203.0.113.99"))
STDOUT.binmode; STDOUT.write(reply.encode)
RUBY
chmod +x "$BIN_DIR"/*

export PATH="$BIN_DIR:$PATH"
export CLASH_APP_DIR="$APP_DIR"
export CLASH_ENTRY_STATE_DIR="$TEST_ROOT/state"
export CLASH_ENTRY_REPORT_DIR="$TEST_ROOT/reports"
export CLASH_ENTRY_TEST_ROUNDS=1
export CLASH_ENTRY_SAMPLE_PORTS=2
export CLASH_ENTRY_MAX_CONCURRENCY=2
export CLASH_TEST_NC_LOG="$TEST_ROOT/nc.log"
export CLASH_TEST_DOH_LOG="$TEST_ROOT/doh.log"
export CLASH_TEST_CURL_ERRORS="$TEST_ROOT/curl-errors"
REPORT="$CLASH_ENTRY_STATE_DIR/latest-report.tsv"

"$PROJECT_DIR/clash-entry-ip.sh" diagnose >"$TEST_ROOT/output" 2>"$TEST_ROOT/errors"
for ip in 203.0.113.11 203.0.113.12 203.0.113.20 203.0.113.21; do
  awk -F '\t' -v ip="$ip" '$1==ip&&$2=="yes"&&$3==2&&$4==2{ok=1}END{exit !ok}' "$REPORT"
  grep -q "$ip" "$CLASH_TEST_NC_LOG"
done
awk -F '\t' '$1=="192.0.2.10"&&$2=="no"{ok=1}END{exit !ok}' "$REPORT"
[ "$(awk -F '\t' '$1=="203.0.113.20"{n++}END{print n+0}' "$REPORT")" = 1 ]
grep '203.0.113.20' "$REPORT" | grep -q 'runtime:nameserver:1'
grep '203.0.113.20' "$REPORT" | grep -q 'runtime:nameserver:2'
grep '203.0.113.20' "$REPORT" | grep -q 'subscription:nameserver:1'
# 本地 DNS 独有的响应不能被归因给其配置中的两个 DoH。
awk -F '\t' '$1=="203.0.113.11"{if($9!~/Clash 本地 DNS 返回（127.0.0.1:7874；实际命中上游未知）/||$9~/DoH|one.example|two.example/)exit 1;ok=1}END{if(!ok)exit 1}' "$REPORT"
# 上游直查结果带实际应答端点；两个配置中相同 URL 只展示一次。
awk -F '\t' '$1=="203.0.113.21"{if($9!~/订阅 DoH #2 直接响应（two.example.test:8443；运行配置同址）/||$9~/one.example|Clash 本地/)exit 1;ok=1}END{if(!ok)exit 1}' "$REPORT"
grep -q '^# dns_config.*one.example.test:8443' "$REPORT"
grep -q '^# source_scope' "$REPORT"
grep -q 'DNS 编号对照（完整地址见报告）' "$TEST_ROOT/output"
! grep -q '203.0.113.99' "$REPORT"
! grep -q 'private-route' "$TEST_ROOT/output" "$TEST_ROOT/errors" "$REPORT"
# 两个上游各自查询；相同 URL 出现在订阅和运行配置中时不重复请求。
[ "$(wc -l <"$CLASH_TEST_DOH_LOG" | tr -d ' ')" = 3 ]
[ "$(grep -c 'one.example.test' "$CLASH_TEST_DOH_LOG")" = 2 ]
[ "$(grep -c 'two.example.test' "$CLASH_TEST_DOH_LOG")" = 1 ]

for failure in http malformed; do
  CLASH_TEST_DOH_FAILURE="$failure" "$PROJECT_DIR/clash-entry-ip.sh" diagnose >"$TEST_ROOT/output" 2>"$TEST_ROOT/errors"
  awk -F '\t' '$1=="203.0.113.20"&&$2=="yes"{ok=1}END{exit !ok}' "$REPORT"
  ! grep -q '203.0.113.21' "$REPORT"
  grep -q 'runtime:nameserver:2.*DNS 查询失败' "$TEST_ROOT/errors"
  ! grep -q 'private-route' "$TEST_ROOT/errors"
done

# 同域名、同端口但私有路径不同的两个上游不能因脱敏而合并归属。
for file in "$APP_DIR/profiles/main.yaml" "$APP_DIR/clash-verge.yaml"; do
  sed 's@two.example.test:8443/dns-query/private-route@one.example.test:8443/dns-query/second-private-route@' "$file" >"$TEST_ROOT/updated"
  cp "$TEST_ROOT/updated" "$file"
done
:>"$CLASH_TEST_DOH_LOG"
"$PROJECT_DIR/clash-entry-ip.sh" diagnose >"$TEST_ROOT/output" 2>"$TEST_ROOT/errors"
awk -F '\t' '$1=="203.0.113.20"{if($9!~/订阅 DoH #1 直接响应（one.example.test:8443/||$9!~/订阅 DoH #2 直接响应（one.example.test:8443/)exit 1;ok=1}END{if(!ok)exit 1}' "$REPORT"
awk -F '\t' '$1=="203.0.113.21"{if($9!~/订阅 DoH #2 直接响应（one.example.test:8443/||$9~/DoH #1/)exit 1;ok=1}END{if(!ok)exit 1}' "$REPORT"
[ "$(wc -l <"$CLASH_TEST_DOH_LOG" | tr -d ' ')" = 3 ]
! grep -q 'private-route' "$TEST_ROOT/output" "$TEST_ROOT/errors" "$REPORT"

# 运行配置的 DNS 不可解析时，仍可从原始订阅补充候选。
printf 'dns: [\n' >"$APP_DIR/clash-verge.yaml"
"$PROJECT_DIR/clash-entry-ip.sh" diagnose >"$TEST_ROOT/output" 2>"$TEST_ROOT/errors"
awk -F '\t' '$1=="203.0.113.21"&&$2=="yes"{ok=1}END{exit !ok}' "$REPORT"
grep -q '无法读取 runtime' "$TEST_ROOT/errors"

printf 'DNS 候选测试通过\n'
