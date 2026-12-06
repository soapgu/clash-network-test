#!/usr/bin/env bash
set -u

APP_DIR="${CLASH_APP_DIR:-$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev}"
RUNTIME_CONFIG="${CLASH_RUNTIME_CONFIG:-$APP_DIR/clash-verge.yaml}"
BASE_CONFIG="${CLASH_BASE_CONFIG:-$APP_DIR/config.yaml}"
PROFILES_CONFIG="${CLASH_PROFILES_CONFIG:-$APP_DIR/profiles.yaml}"
PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
STATE_DIR="${CLASH_ENTRY_STATE_DIR:-$PROJECT_DIR/.state}"
REPORT_DIR="${CLASH_ENTRY_REPORT_DIR:-$PROJECT_DIR/reports}"
BACKUP_ROOT="${CLASH_ENTRY_BACKUP_DIR:-$APP_DIR/entry-ip-backups}"
LATEST_REPORT="$STATE_DIR/latest-report.tsv"
CURRENT_BACKUP="$BACKUP_ROOT/current"
REPORT_TTL="${CLASH_ENTRY_REPORT_TTL:-1800}"
TEST_ROUNDS="${CLASH_ENTRY_TEST_ROUNDS:-5}"
SAMPLE_PORT_COUNT="${CLASH_ENTRY_SAMPLE_PORTS:-12}"
CONNECT_TIMEOUT="${CLASH_ENTRY_CONNECT_TIMEOUT:-3}"
MAX_CONCURRENCY="${CLASH_ENTRY_MAX_CONCURRENCY:-8}"
CONNECTIVITY_URLS="${CLASH_ENTRY_CONNECTIVITY_URLS:-https://www.baidu.com/ https://www.taobao.com/ https://www.qq.com/favicon.ico}"
CONNECTIVITY_TIMEOUT="${CLASH_ENTRY_CONNECTIVITY_TIMEOUT:-5}"
MONITOR_INTERVAL="${CLASH_ENTRY_MONITOR_INTERVAL:-60}"
FAIL_THRESHOLD="${CLASH_ENTRY_FAIL_THRESHOLD:-3}"
MONITOR_STATE="$STATE_DIR/monitor-state.tsv"
MONITOR_LOG="$STATE_DIR/monitor.log"
MONITOR_ERROR_LOG="$STATE_DIR/monitor-error.log"
MONITOR_LABEL="${CLASH_ENTRY_MONITOR_LABEL:-com.clash-entry-ip.monitor}"
LAUNCH_AGENT_DIR="${CLASH_ENTRY_LAUNCH_AGENT_DIR:-$HOME/Library/LaunchAgents}"
MONITOR_PLIST="$LAUNCH_AGENT_DIR/$MONITOR_LABEL.plist"
MANAGED_BEGIN='// CLASH_ENTRY_IP_MANAGED_BEGIN'
TAB=$(printf '\t')

log(){ printf '%s\n' "$*"; }
die(){ printf '错误：%s\n' "$*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"; }
check_files(){ [ -f "$RUNTIME_CONFIG" ]&&[ -f "$BASE_CONFIG" ]&&[ -f "$PROFILES_CONFIG" ] || die 'Clash Verge配置文件不完整'; }
safe_dirs(){ mkdir -p "$STATE_DIR" "$REPORT_DIR"; chmod 700 "$STATE_DIR" "$REPORT_DIR" 2>/dev/null||true; }
is_ipv4(){ awk -F. 'NF!=4{exit 1}{for(i=1;i<=4;i++)if($i!~/^[0-9]+$/||$i>255)exit 1}' <<EOF
$1
EOF
}
positive_int(){ case "$1" in ''|*[!0-9]*|0)return 1;;*)return 0;;esac; }
fingerprint(){ shasum -a 256 "$1"|awk '{print $1}'; }
scalar(){ sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" "$2"|head -1|sed -E "s/^['\"]//;s/['\"]$//"; }
state_value(){ [ -f "$MONITOR_STATE" ]&&awk -F '\t' -v k="$1" '$1==k{print $2;exit}' "$MONITOR_STATE"; }
write_monitor_state(){
 local tmp="$MONITOR_STATE.tmp.$$"
 safe_dirs
 printf 'status\t%s\nchecked_epoch\t%s\nchecked_at\t%s\ninternet_success\t%s\ninternet_total\t%s\ncurrent_ip\t%s\nconsecutive_failures\t%s\nrecommended_ip\t%s\nnotified_signature\t%s\nnotification_at\t%s\n' \
  "$1" "$(date +%s)" "$(date '+%Y-%m-%d %H:%M:%S %z')" "$2" "$3" "$4" "$5" "$6" "$7" "$8">"$tmp"
 chmod 600 "$tmp" 2>/dev/null||true;mv "$tmp" "$MONITOR_STATE"
}

# uid、名称、原始文件、脚本文件
current_profile(){ ruby --disable-gems -ryaml -e '
d=YAML.load_file(ARGV[0])||{}; a=d["items"]||d["profiles"]||d; a=a.values if a.is_a?(Hash); a=Array(a)
p=a.find{|x|x.is_a?(Hash)&&x["uid"]==d["current"]&&x["type"]=="remote"};abort "current profile missing" unless p&&p["file"]
s=a.find{|x|x.is_a?(Hash)&&x["uid"]==(p["option"]||{})["script"]&&x["type"]=="script"};abort "script missing" unless s&&s["file"]
v=[p["uid"],p["name"].to_s,p["file"],s["file"]];abort "invalid metadata" if v.any?{|x|x.to_s=~/[\t\r\n]/};puts v.join("\t")' "$PROFILES_CONFIG"; }

# 优先按 YAML 读取节点，保留对格式不规范的旧订阅的容错提取。
extract_nodes(){
 ruby --disable-gems -ryaml - "$1" <<'RUBY'
def out(name, server, port)
  fields = [name, server, port].map { |value| value.to_s.strip.gsub(/[\t\r\n]/, " ") }
  return if fields[1].empty? || !fields[2].match?(/\A\d+\z/)
  info = fields[0].match?(/官网地址|剩余流量|流量剩余|套餐时间|到期时间|订阅到期/)
  puts (fields + [info ? "yes" : "no"]).join("\t")
end

begin
  config = YAML.safe_load(File.read(ARGV[0]), aliases: true)
rescue Psych::Exception
  # 订阅中的其他条目可能有语法问题，尝试从文本中提取可用节点。
else
  proxies = config["proxies"] if config.is_a?(Hash)
  if proxies.is_a?(Array)
    proxies.each do |node|
      out(node["name"], node["server"], node["port"]) if node.is_a?(Hash)
    end
  end
  exit
end

def legacy_out(*fields)
  out(*fields.map { |value| value.to_s.strip.sub(/\A["']/, "").sub(/["']\z/, "") })
end

inside=false;n=s=p=nil
File.foreach(ARGV[0]) do|l|
 if !inside;inside=true if l=~/^proxies:\s*$/;next;end
 break if l=~/^[^\s#-][^:]*:/
 if l=~/^\s*-\s*\{(.*)\}\s*$/;b=$1;legacy_out(b[/\bname:\s*(.*?)(?=,\s*[\w-]+:)/,1],b[/\bserver:\s*([^,}]+)/,1],b[/\bport:\s*([^,}]+)/,1]);n=s=p=nil;next;end
 if l=~/^\s*-\s*name:\s*(.*)$/;legacy_out(n,s,p);n=$1;s=p=nil;next;end
 s=$1 if l=~/^\s+server:\s*(.*?)\s*$/;p=$1 if l=~/^\s+port:\s*(.*?)\s*$/
end
legacy_out(n,s,p)
RUBY
}

classify(){
 awk -F '\t' '$4!="yes"&&$2!=""&&$3~/^[0-9]+$/{print}' "$1">"$2.real"
 [ -s "$2.real" ]||{ printf 'empty\t-\n'>"$2";return; }
 awk -F '\t' 'function ip(s,a,i){if(split(s,a,".")!=4)return 0;for(i=1;i<=4;i++)if(a[i]!~/^[0-9]+$/||a[i]>255)return 0;return 1}{if(ip($2))x[$2]++;else h[tolower($2)]++}END{for(v in h)print "host\t"v"\t"h[v];for(v in x)print "ip\t"v"\t"x[v]}' "$2.real"|sort>"$2.entries"
 local h i;h=$(awk -F '\t' '$1=="host"{n++}END{print n+0}' "$2.entries");i=$(awk -F '\t' '$1=="ip"{n++}END{print n+0}' "$2.entries")
 if [ "$h" -gt 0 ]&&[ "$i" -gt 0 ];then printf 'mixed\t-\n'>"$2";elif [ "$i" -eq 1 ];then awk -F '\t' '$1=="ip"{print "single_ip\t"$2}' "$2.entries">"$2";elif [ "$i" -gt 1 ];then printf 'multiple_ips\t-\n'>"$2";elif [ "$h" -eq 1 ];then awk -F '\t' '$1=="host"{print "single_domain\t"$2}' "$2.entries">"$2";else printf 'multiple_domains\t-\n'>"$2";fi
}

nameservers(){ ruby --disable-gems -ryaml -e 'begin;d=YAML.load_file(ARGV[0])||{};x=d["dns"]||{};(Array(x["nameserver"])+Array(x["default-nameserver"])+Array(x["proxy-server-nameserver"])).each{|v|puts v if v.to_s=~/\A(?:\d{1,3}\.){3}\d{1,3}\z/};rescue StandardError;end' "$RUNTIME_CONFIG"|sort -u; }
# 分别查询订阅上游，避免内核缓存只返回其中一个地址；不输出 DoH 私有路径。
subscription_candidates(){
 ruby --disable-gems -ryaml -ruri -rresolv -ropen3 -rdigest - "$1" "$RUNTIME_CONFIG" "$2" "$3" <<'RUBY'
domain, runtime, raw, inventory = ARGV
jobs = {}
def dns_config(path)
  # 只解析顶层 dns 块，兼容原始订阅中格式不规范的展示节点。
  lines = []; inside = false
  File.foreach(path) do |line|
    unless inside
      next unless line =~ /^dns:/
      inside = true
    else
      break if line =~ /^[^\s#]/
    end
    lines << line
  end
  (YAML.load(lines.join) || {}).fetch("dns", {}) || {}
end
def ipv4?(value)
  parts = value.to_s.split(".", -1)
  parts.size == 4 && parts.all? { |p| p =~ /\A\d{1,3}\z/ && p.to_i <= 255 }
end
def query_doh(url, domain)
  current = domain; visited = []
  8.times do
    raise "CNAME loop" if visited.include?(current)
    visited << current
    query = Resolv::DNS::Message.new(rand(65536)); query.rd = 1
    query.add_question(current, Resolv::DNS::Resource::IN::A)
    body, _, status = Open3.capture3("curl", "--silent", "--fail", "--noproxy", "*",
      "--connect-timeout", "3", "--max-time", "5", "--max-filesize", "65535",
      "-H", "Content-Type: application/dns-message", "-H", "Accept: application/dns-message",
      "--data-binary", "@-", url, :stdin_data => query.encode, :binmode => true)
    raise "DoH request failed" unless status.success?
    reply = Resolv::DNS::Message.decode(body)
    raise "invalid DNS response" unless reply.id == query.id && reply.qr == 1 && reply.tc == 0
    return [] if reply.rcode == 3 # NXDOMAIN
    raise "DNS server error" unless reply.rcode == 0
    records = reply.answer
    # 只接受查询域名及其 CNAME 链上的 A 记录，忽略无关附加地址。
    chain = [current.downcase.sub(/\.$/, "")]
    8.times do
      cname = records.find { |name, _, rr| name.to_s.downcase == chain.last && rr.is_a?(Resolv::DNS::Resource::IN::CNAME) }
      break unless cname
      target = cname[2].name.to_s.downcase
      raise "CNAME loop" if chain.include?(target)
      chain << target
    end
    ips = records.select { |name, _, rr| chain.include?(name.to_s.downcase) && rr.is_a?(Resolv::DNS::Resource::IN::A) }.map { |_, _, rr| rr.address.to_s }
    return ips unless ips.empty?
    return [] if chain.size == 1
    current = chain.last
  end
  raise "CNAME chain too long"
end
[["runtime", runtime], ["subscription", raw]].each do |source, path|
  begin
    dns = dns_config(path)
    next unless dns.is_a?(Hash)
    entries = []
    if source == "runtime" && dns["enable"] != false && dns["listen"].is_a?(String)
      listen = dns["listen"].sub(/\A0\.0\.0\.0:/, "127.0.0.1:").sub(/\A\[::\]:/, "[::1]:")
      entries << ["mihomo-dns", "udp://#{listen}"]
    end
    %w[proxy-server-nameserver nameserver fallback].each do |field|
      Array(dns[field]).each_with_index { |value, i| entries << ["#{source}:#{field}:#{i + 1}", value] }
    end
    entries.each do |label, value|
      next unless value.is_a?(String) && !value.empty?
      protocol = value.include?("://") ? value.split("://", 2).first : "udp"
      (jobs[value] ||= []) << "#{label}:#{protocol}"
    end
  rescue StandardError
    warn "警告：无法读取 #{source} 的 DNS 配置，继续使用其他候选来源"
  end
end
servers = {}
jobs.each do |value, labels|
  begin
    uri = URI.parse(value.include?("://") ? value : "udp://#{value}")
    raise "invalid DNS server" unless uri.hostname
    host = uri.hostname.include?(":") ? "[#{uri.hostname}]" : uri.hostname
    endpoint = "#{host}:#{uri.port || (uri.scheme == 'https' ? 443 : 53)}"
    raise "invalid DNS endpoint" if endpoint =~ /[\s,@~]/
    servers[value] = { :uri => uri, :labels => labels.uniq, :endpoint => endpoint,
      :identity => Digest::SHA256.hexdigest(value)[0, 12] }
  rescue StandardError
    warn "警告：#{labels.uniq.join(',')} DNS 地址暂不支持，继续使用其他候选来源"
  end
end
local_endpoints = servers.values.select { |s| s[:labels].include?("mihomo-dns:udp") }.map { |s| s[:endpoint] }
File.open(inventory, "w") do |file|
  servers.each_value do |server|
    local = local_endpoints.include?(server[:endpoint]) ? ":local" : ""
    server[:tags] = server[:labels].map { |label| "#{label}#{local}@#{server[:endpoint]}~#{server[:identity]}" }
    file.puts server[:tags].join(",")
  end
end
servers.to_a.each_slice(8) do |batch|
  batch.map do |value, server|
    labels = server[:labels]
    Thread.new do
      begin
        # 带 # 的 Mihomo 专用参数交由本地内核处理，不擅自丢弃其代理或安全语义。
        raise "unsupported DNS options" if value.include?("#")
        uri = server[:uri]
        case uri.scheme
        when "https"
          ips = query_doh(value, domain)
        when "udp", "tcp"
          raise "invalid DNS server" unless uri.hostname && uri.userinfo.nil?
          args = ["dig", "@#{uri.hostname}", "-p", (uri.port || 53).to_s, "+time=2", "+tries=1", "+short"]
          args << "+tcp" if uri.scheme == "tcp"
          out, _, status = Open3.capture3(*args, "A", domain)
          raise "DNS request failed" unless status.success?
          ips = out.lines.map(&:strip).select { |v| ipv4?(v) }
        else
          raise "unsupported DNS protocol"
        end
        [server[:tags], ips.select { |ip| ipv4?(ip) }.uniq]
      rescue StandardError
        warn "警告：#{labels.uniq.join(',')} DNS 查询失败或格式暂不支持，继续使用其他候选来源"
        [[], []]
      end
    end
  end.each do |thread|
    labels, ips = thread.value
    ips.each { |ip| labels.each { |label| puts "#{ip}\t#{label}" } }
  end
end
RUBY
}
discover(){
 local domain=$1 output=$2 root;:>"$output"
 add(){ local src=$1;shift;"$@" 2>/dev/null|awk -v s="$src" '{for(i=1;i<=NF;i++)if($i~/^([0-9]{1,3}\.){3}[0-9]{1,3}$/)print $i"\t"s}'>>"$output"||true; }
 add system dig +short A "$domain";command -v dscacheutil>/dev/null&&add cache dscacheutil -q host -a name "$domain"
 nameservers|while read -r ns;do [ -n "$ns" ]&&add "resolver:$ns" dig "@$ns" +short A "$domain";done
 subscription_candidates "$domain" "$3" "$output.sources">>"$output"
 root=$(awk -F. '{print $(NF-1)"."$NF}'<<<"$domain");dig +short NS "$root" 2>/dev/null|sed 's/\.$//'|while read -r ns;do [ -n "$ns" ]&&add "authority:$ns" dig "@$ns" +short A "$domain";done
 awk -F '\t' 'function ok(s,a,i){if(split(s,a,".")!=4)return 0;for(i=1;i<=4;i++)if(a[i]!~/^[0-9]+$/||a[i]>255)return 0;return 1}ok($1){if(!z[$1,$2]++)v[$1]=v[$1](v[$1]?",":"")$2}END{for(i in v)print i"\t"v[i]}' "$output"|sort -t. -k1,1n -k2,2n -k3,3n -k4,4n>"$output.tmp";mv "$output.tmp" "$output"
}

# 保留机器可读的来源标签，另附中文说明用于终端选择和报告阅读。
source_labels(){
 awk -F '\t' -v column="$1" -v mode="${2:-evidence}" '
 BEGIN{OFS="\t"}
 function append_item(list,value){return list==""?value:list"、"value}
 function describe(tag,same_runtime,a,parts,address,port,n,origin,role,protocol,suffix,response){
  split(tag,parts,"@");n=split(parts[1],a,":");split(parts[2],address,"~")
  suffix=address[1]
  if(mode=="short_config"&&length(suffix)>36){n=split(suffix,port,":");suffix=substr(suffix,1,8)"…:"port[n]}
  if(same_runtime&&mode!="short_config")suffix=suffix"；运行配置同址"
  if(tag=="system")return "系统 DNS 查询（应答服务器未记录）"
  if(tag=="cache")return "系统主机查询（缓存或 hosts 等，应答上游未记录）"
  if(tag=="mihomo-dns"||a[1]=="mihomo-dns"||a[5]=="local"){
   if(mode=="config"||mode=="short_config")return "Clash 本地 DNS（"address[1]"）"
   return "Clash 本地 DNS 返回（"address[1]"；实际命中上游未知）"
  }
  if(a[1]=="authority")return "权威 DNS 直接响应（"substr(tag,11)"）"
  if(a[1]=="resolver"){
   origin=(a[2]=="119.28.28.28"||a[2]=="119.29.29.29"||a[2]=="223.5.5.5"||a[2]=="223.6.6.6")?"公共 DNS":"配置 DNS"
   return origin" 直接响应（"substr(tag,10)"）"
  }
  if(a[1]=="subscription"||a[1]=="runtime"){
   origin=a[1]=="subscription"?"订阅":"运行配置"
   role=a[2]=="proxy-server-nameserver"?"节点解析 ":(a[2]=="fallback"?"备用解析 ":"")
   protocol=a[4]=="https"?"DoH":(a[4]=="tcp"?"TCP DNS":(a[4]=="udp"?"UDP DNS":"DNS"))
   if(mode=="short_config")return origin" "role"DNS #"a[3]"（"suffix"）"
   response=mode=="config"?"":" 直接响应"
   return origin" "role protocol" #"a[3] response"（"suffix"）"
  }
  return tag
 }
 function labels(tags,a,seen,subscription,runtime,parts,kind,n,i,label,key,result){
  n=split(tags,a,",");split("",seen);split("",subscription);split("",runtime);result=""
  # 只合并完整 URL 相同的查询；隐藏路径仍由摘要区分，不能仅按域名合并。
  for(i=1;i<=n;i++){
   split(a[i],parts,"@");split(parts[1],kind,":");key=parts[2]
   if(key!=""&&kind[1]=="subscription")subscription[key]=1
   if(key!=""&&kind[1]=="runtime")runtime[key]=1
  }
  for(i=1;i<=n;i++){
   split(a[i],parts,"@");split(parts[1],kind,":");key=parts[2]
   if(key!=""&&kind[1]=="runtime"&&subscription[key])continue
   label=describe(a[i],key!=""&&kind[1]=="subscription"&&runtime[key]);if(label==""||seen[label]++)continue
   if(result!="")result=result"、"
   result=result label
  }
  return result==""?"未知来源":result
 }
 # 日常选择只显示三组结论；完整端点和配置证据仍保存在报告中。
 function brief(tags,a,subscription,seen,parts,kind,n,i,key,label,subtext,localtext,other,public_count,configured_count,authority_count,system_seen,cache_seen){
  n=split(tags,a,",");split("",subscription);split("",seen)
  for(i=1;i<=n;i++){
   split(a[i],parts,"@");split(parts[1],kind,":")
   if(kind[1]=="subscription"&&kind[5]!="local")subscription[parts[2]]=1
  }
  for(i=1;i<=n;i++){
   split(a[i],parts,"@");split(parts[1],kind,":");key=parts[2]
   if(kind[1]=="mihomo-dns"||kind[5]=="local"){localtext="返回过此 IP（具体上游未知）";continue}
   if(kind[1]=="subscription"||kind[1]=="runtime"){
    if(kind[1]=="runtime"&&subscription[key])continue
    label=(kind[2]=="proxy-server-nameserver"?"节点 ":(kind[2]=="fallback"?"备用 ":""))"DNS #"kind[3]
    if(kind[1]=="subscription"){
     if(!seen["s:"label]++)subtext=append_item(subtext,label)
    }else{
     label="运行配置 "label
     if(!seen["r:"label]++)other=append_item(other,label)
    }
   }else if(kind[1]=="resolver"){
    if(!seen[a[i]]++){
     if(kind[2]=="119.28.28.28"||kind[2]=="119.29.29.29"||kind[2]=="223.5.5.5"||kind[2]=="223.6.6.6")public_count++
     else configured_count++
    }
   }else if(kind[1]=="authority"){
    if(!seen[a[i]]++)authority_count++
   }else if(a[i]=="system")system_seen=1
   else if(a[i]=="cache")cache_seen=1
  }
  if(public_count)other=append_item(other,"公共 DNS（"public_count" 个）")
  if(configured_count)other=append_item(other,"配置 DNS（"configured_count" 个）")
  if(authority_count)other=append_item(other,"权威 DNS（"authority_count" 个）")
  if(system_seen)other=append_item(other,"系统 DNS")
  if(cache_seen)other=append_item(other,"系统主机查询")
  print $0,(subtext==""?"本轮未获取到此 IP":subtext" 返回过此 IP"),localtext,other
 }
 {if(mode=="brief")brief($column);else print $0,labels($column)}'
}

select_ports(){ awk -v w="$SAMPLE_PORT_COUNT" '{a[++n]=$1;if($1==9051)f=n}END{if(n<=w){for(i=1;i<=n;i++)print a[i];exit}for(i=0;i<w;i++)s[1+int(i*(n-1)/(w-1))]=1;if(f&&!s[f]){s[f]=1;for(i=n;i>=1;i--)if(s[i]&&i!=f){delete s[i];break}}for(i=1;i<=n;i++)if(s[i])print a[i]}' "$1">"$2"; }
probe(){ local st en ok ms;st=$(perl -MTime::HiRes=time -e 'printf "%.6f",time');if nc -G "$CONNECT_TIMEOUT" -vz "$1" "$2">/dev/null 2>&1;then ok=1;else ok=0;fi;en=$(perl -MTime::HiRes=time -e 'printf "%.6f",time');ms=$(awk -v a="$st" -v b="$en" 'BEGIN{printf "%.3f",(b-a)*1000}');printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$ok" "$ms"; }
run_tasks(){ :>"$2";export CLASH_ENTRY_CONNECT_TIMEOUT="$CONNECT_TIMEOUT" CLASH_ENTRY_RESULTS_FILE="$2";xargs -P "$MAX_CONCURRENCY" -n 2 "$0" __probe<"$1"; }

connectivity_probe(){
 local code
 code=$(env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
  curl --head --noproxy '*' --proxy '' --connect-timeout "$CONNECTIVITY_TIMEOUT" --max-time "$CONNECTIVITY_TIMEOUT" --silent --output /dev/null --write-out '%{http_code}' "$1" 2>/dev/null||true)
 case "$code" in [234][0-9][0-9])return 0;;*)return 1;;esac
}
connectivity_check(){
 local work url total=0 success=0 pid
 work=$(mktemp -d "${TMPDIR:-/tmp}/entry-connectivity.XXXXXX")||return 1
 for url in $CONNECTIVITY_URLS;do
  total=$((total+1));(connectivity_probe "$url"&&printf '1\n'||printf '0\n')>"$work/$total"&
 done
 wait
 for pid in "$work"/*;do [ "$(cat "$pid")" = 1 ]&&success=$((success+1));done
 rm -rf "$work";CONNECTIVITY_SUCCESS=$success;CONNECTIVITY_TOTAL=$total
 [ "$total" -gt 0 ]&&[ "$success" -ge 2 ]&&return 0
 [ "$success" -eq 1 ]&&return 2
 return 1
}

current_lock(){
 local meta uid name raw script sp ip domain
 check_files;meta=$(current_profile)||return 1;IFS="$TAB" read -r uid name raw script<<<"$meta";sp="$APP_DIR/profiles/$script"
 [ -f "$sp" ]||return 1;ip=$(managed pinnedIp "$sp");domain=$(managed domain "$sp")
 [ -n "$domain" ]&&[ -n "$ip" ]&&is_ipv4 "$ip"||return 1
 printf '%s\t%s\t%s\n' "$domain" "$ip" "$APP_DIR/profiles/$raw"
}
quick_entry_check(){
 local ip=$1 domain=$2 raw=$3 work nodes ports samples p
 work=$(mktemp -d "${TMPDIR:-/tmp}/entry-health.XXXXXX")||return 1
 nodes="$work/nodes";extract_nodes "$raw">"$nodes";ports="$work/ports"
 awk -F '\t' -v d="$domain" '$4!="yes"&&tolower($2)==tolower(d){print $3}' "$nodes"|sort -nu>"$ports"
 [ -s "$ports" ]||{ rm -rf "$work";return 1;};samples="$work/samples";select_ports "$ports" "$samples"
 while read -r p;do nc -G "$CONNECT_TIMEOUT" -vz "$ip" "$p">/dev/null 2>&1||{ rm -rf "$work";return 1;};done<"$samples"
 rm -rf "$work"
}
recommended_other(){ awk -F '\t' -v current="$1" '$1~/^([0-9]+\.){3}[0-9]+$/&&$2=="yes"&&$1!=current{print $1;exit}' "$LATEST_REPORT"; }
send_notification(){
 local current=$1 recommended=$2
 command -v osascript>/dev/null 2>&1||return 0
 osascript -e 'on run argv' -e 'display notification ("当前 " & item 1 of argv & " 连续失败，建议切换到 " & item 2 of argv & "；运行 clash-entry-ip.sh switch") with title "Clash 入口 IP 异常"' -e 'end run' "$current" "$recommended">/dev/null 2>&1||true
}

header(){ cat >"$1" <<EOF
# generated_epoch	$(date +%s)
# generated_at	$(date '+%Y-%m-%d %H:%M:%S %z')
# status	$2
# skip_reason	$3
# profile_uid	$4
# profile_name	$5
# raw_file	$6
# raw_fingerprint	$7
# domain	$8
# tested_ports	$9
# test_rounds	$TEST_ROUNDS
EOF
}
publish(){ cp "$1" "$LATEST_REPORT";chmod 600 "$1" "$LATEST_REPORT" 2>/dev/null||true; }
skip(){ header "$3" skipped "$1" "$4" "$5" "$6" "$7" "${8:--}" -;printf '# detail\t%s\n' "$2">>"$3";publish "$3";log "跳过：$2";log "报告：$3"; }

diagnose(){
 need ruby;need dig;need nc;need perl;need xargs;need shasum;need curl;check_files;safe_dirs
 local work meta uid name raw script rawpath hash nodes cls kind target report candidates count ports samples pcsv tasks results ip p r desc ipv6 recommended alternatives unavailable
 work=$(mktemp -d "${TMPDIR:-/tmp}/entry-diag.XXXXXX")||die '无法创建临时目录';trap 'rm -rf "${work:-}"' EXIT INT TERM
 meta=$(current_profile)||die '无法定位当前订阅';IFS="$TAB" read -r uid name raw script<<<"$meta";rawpath="$APP_DIR/profiles/$raw";[ -f "$rawpath" ]||die "找不到原始订阅：$rawpath";hash=$(fingerprint "$rawpath")
 nodes="$work/nodes";extract_nodes "$rawpath">"$nodes";cls="$work/class";classify "$nodes" "$cls";IFS="$TAB" read -r kind target<"$cls";report="$REPORT_DIR/diagnosis-$(date '+%Y%m%d-%H%M%S').tsv";log "当前订阅：${name:-$uid}（${uid}）"
 case "$kind" in
 empty)skip no_real_nodes '没有识别到可检测的真实代理节点' "$report" "$uid" "$name" "$raw" "$hash";return;;
 single_ip)skip fixed_ip "订阅已直接使用固定 IP ${target}，无需锁定" "$report" "$uid" "$name" "$raw" "$hash";return;;
 multiple_ips)desc=$(awk -F '\t' '$1=="ip"{printf "%s%s（%s个节点）",s,$2,$3;s=", "}' "$cls.entries");skip multiple_ips "原始订阅包含多个独立 IP：${desc}；不能安全替换为单一入口" "$report" "$uid" "$name" "$raw" "$hash";return;;
 mixed)skip mixed_endpoints '订阅同时包含域名和字面量 IP，无法确认统一入口' "$report" "$uid" "$name" "$raw" "$hash";return;;
 multiple_domains)desc=$(awk -F '\t' '$1=="host"{printf "%s%s（%s个节点）",s,$2,$3;s=", "}' "$cls.entries");skip multiple_domains "订阅包含多个真实入口域名：${desc}；不能统一锁定" "$report" "$uid" "$name" "$raw" "$hash";return;;esac
 candidates="$work/candidates";log "正在发现 $target 的入口 IPv4…";discover "$target" "$candidates" "$rawpath";count=$(wc -l<"$candidates"|tr -d ' ')
 if [ -s "$candidates.sources" ];then
  log 'DNS 编号对照（完整地址见报告）：'
  source_labels 1 short_config <"$candidates.sources"|awk -F '\t' '{printf "  %s\n",$2}'
 fi
 if [ "$count" -eq 0 ];then ipv6=$(dig +short AAAA "$target" 2>/dev/null|head -1);if [ -n "$ipv6" ];then skip ipv6_only "$target 仅发现 IPv6入口，当前脚本暂不支持" "$report" "$uid" "$name" "$raw" "$hash" "$target";else skip no_ipv4 "$target 没有解析到有效 IPv4" "$report" "$uid" "$name" "$raw" "$hash" "$target";fi;return;fi
 ports="$work/ports";awk -F '\t' -v d="$target" '$4!="yes"&&tolower($2)==d{print $3}' "$nodes"|sort -nu>"$ports";samples="$work/samples";select_ports "$ports" "$samples";pcsv=$(paste -sd, "$samples")
 log '来源说明：“返回过”表示本轮查询取得了此 IP；不表示 Clash 当前正在连接它。'
 log '候选入口：';source_labels 2 brief <"$candidates"|awk -F '\t' '{printf "  %s\n    订阅来源：%s\n",$1,$(NF-2);if($(NF-1)!="")printf "    Clash 本地 DNS：%s\n",$(NF-1);if($NF!="")printf "    其他来源：%s\n",$NF}';log "测试端口：${pcsv}；每个 IP × 端口测试 ${TEST_ROUNDS}次"
 tasks="$work/tasks";:>"$tasks";while IFS="$TAB" read -r ip _;do while read -r p;do r=1;while [ "$r" -le "$TEST_ROUNDS" ];do printf '%s %s\n' "$ip" "$p">>"$tasks";r=$((r+1));done;done<"$samples";done<"$candidates";results="$work/results";run_tasks "$tasks" "$results"
 header "$report" testable - "$uid" "$name" "$raw" "$hash" "$target" "$pcsv"
 printf '# source_scope\t仅记录本轮实际返回该 IP 的查询对象；本地 DNS 的具体命中上游未记录\n'>>"$report"
 if [ -s "$candidates.sources" ];then source_labels 1 config <"$candidates.sources"|awk -F '\t' '{printf "# dns_config\t%s\t%s\n",$1,$2}'>>"$report";fi
 printf 'ip\teligible\tsuccess\ttotal\tsuccess_rate\taverage_ms\tfailed_ports\tsources\tsource_labels\n'>>"$report"
 awk -F '\t' 'FNR==NR{s[$1]=$2;ip[++n]=$1;next}{t[$1]++;o[$1]+=$3;d[$1]+=$4;if(!$3)f[$1,$2]=1}END{for(i=1;i<=n;i++){x=ip[i];q="";for(k in f){split(k,p,SUBSEP);if(p[1]==x)q=q (q?",":"") p[2]}printf "%s\t%s\t%d\t%d\t%.1f%%\t%.3f\t%s\t%s\n",x,(o[x]==t[x]&&t[x]?"yes":"no"),o[x],t[x],t[x]?100*o[x]/t[x]:0,t[x]?d[x]/t[x]:0,q?q:"-",s[x]}}' "$candidates" "$results"|sort -t "$TAB" -k2,2r -k6,6n|source_labels 8 >>"$report";publish "$report"
 log '检测完成：';source_labels 8 brief <"$report"|awk -F '\t' '$1~/^([0-9]+\.){3}[0-9]+$/{printf "  %s  可用=%s  成功=%s/%s（%s） 平均=%sms  失败端口=%s\n    订阅来源：%s\n",$1,$2,$3,$4,$5,$6,$7,$(NF-2);if($(NF-1)!="")printf "    Clash 本地 DNS：%s\n",$(NF-1);if($NF!="")printf "    其他来源：%s\n",$NF}'
 recommended=$(awk -F '\t' '$2=="yes"{print $1;exit}' "$report")
 if [ -n "$recommended" ];then
  source_labels 8 brief <"$report"|awk -F '\t' -v x="$recommended" '$1==x{printf "推荐 IP：%s\n  订阅来源：%s\n",$1,$(NF-2);if($(NF-1)!="")printf "  Clash 本地 DNS：%s\n",$(NF-1);if($NF!="")printf "  其他来源：%s\n",$NF}'
  alternatives=$(source_labels 8 brief <"$report"|awk -F '\t' -v x="$recommended" '$2=="yes"&&$1!=x{printf "  %s\n    订阅来源：%s\n",$1,$(NF-2);if($(NF-1)!="")printf "    Clash 本地 DNS：%s\n",$(NF-1);if($NF!="")printf "    其他来源：%s\n",$NF}')
  if [ -n "$alternatives" ];then log '可用备选 IP：';log "$alternatives";else log '可用备选 IP：无';fi
 else
  log '推荐 IP：无（没有候选地址通过全部测试）'
 fi
 unavailable=$(awk -F '\t' '$2=="no"{printf "%s%s",s,$1;s=", "}' "$report");log "不可用 IP：${unavailable:-无}";log "报告：$report"
}

rv(){ awk -F '\t' -v k="$1" '$1==k{print $2;exit}' "$LATEST_REPORT"; }
validate(){ local ip=$1 now age meta uid name raw script path;[ -f "$LATEST_REPORT" ]||die '没有检测报告，请先执行 diagnose';[ "$(rv '# status')" = testable ]||die "最近诊断已跳过，不能应用（原因：$(rv '# skip_reason')）";now=$(date +%s);age=$((now-$(rv '# generated_epoch')));[ "$age" -ge 0 ]&&[ "$age" -le "$REPORT_TTL" ]||die '检测报告已过期，请重新诊断';meta=$(current_profile);IFS="$TAB" read -r uid name raw script<<<"$meta";[ "$uid" = "$(rv '# profile_uid')" ]||die '当前订阅已切换，请重新诊断';path="$APP_DIR/profiles/$raw";[ "$(fingerprint "$path")" = "$(rv '# raw_fingerprint')" ]||die '当前订阅已更新，请重新诊断';awk -F '\t' -v x="$ip" '$1==x&&$2=="yes"{z=1}END{exit !z}' "$LATEST_REPORT"||die "$ip 未通过最近一次严格检测"; }
safe_script(){ grep -qF "$MANAGED_BEGIN" "$1"&&return 0;[ "$(sed '/^[[:space:]]*\/\//d' "$1"|tr -d '[:space:]')" = 'functionmain(config,profileName){returnconfig;}' ]; }
managed(){ sed -n "s/^[[:space:]]*const $1 = \"\([^\"]*\)\";.*/\1/p" "$2"|head -1; }
write_script(){ local tmp="$1.tmp.$$";cat >"$tmp" <<EOF
$MANAGED_BEGIN
// 由 clash-entry-ip.sh 管理；使用 reset 取消锁定，或使用 rollback 撤销最近一次变更。
function main(config, profileName) {
  const domain = "$2";
  const pinnedIp = "$3";
  if (Array.isArray(config.proxies)) {
    for (const proxy of config.proxies) {
      if (proxy && proxy.server === domain) proxy.server = pinnedIp;
    }
  }
  return config;
}
// CLASH_ENTRY_IP_MANAGED_END
EOF
chmod --reference="$1" "$tmp" 2>/dev/null||chmod 600 "$tmp";mv "$tmp" "$1"; }
write_passthrough(){ local tmp="$1.tmp.$$";cat >"$tmp" <<'EOF'
// Define main function (script entry)

function main(config, profileName) {
  return config;
}
EOF
chmod --reference="$1" "$tmp" 2>/dev/null||chmod 600 "$tmp";mv "$tmp" "$1"; }
transform(){ awk -v d="$3" -v ip="$4" -v old="$5" '/^proxies:[[:space:]]*$/{p=1;print;next}/^proxy-groups:[[:space:]]*$/{p=0}p&&/^[[:space:]]+server:/{v=$0;sub(/^[[:space:]]+server:[[:space:]]*/,"",v);gsub(/"/,"",v);gsub(sprintf("%c",39),"",v);if(v==d||(old!=""&&v==old)){match($0,/^[[:space:]]+/);printf "%sserver: %s\n",substr($0,RSTART,RLENGTH),ip;n++;next}}{print}END{if(!n)exit 8}' "$1">"$2"||die "运行配置中没有可替换的 $3 节点"; }
reset_transform(){ awk -v old="$3" -v domain="$4" '/^proxies:[[:space:]]*$/{p=1;print;next}/^proxy-groups:[[:space:]]*$/{p=0}p&&/^[[:space:]]+server:/{v=$0;sub(/^[[:space:]]+server:[[:space:]]*/,"",v);gsub(/"/,"",v);gsub(sprintf("%c",39),"",v);if(v==old){match($0,/^[[:space:]]+/);printf "%sserver: %s\n",substr($0,RSTART,RLENGTH),domain;next}}{print}' "$1">"$2"; }

tcp_req(){
 local data=${3:-}
 if [ -n "${CONTROLLER_SECRET:-}" ];then
  if [ -n "$data" ];then curl -sSf --connect-timeout 3 -H "Authorization: Bearer $CONTROLLER_SECRET" -H 'Content-Type: application/json' -X "$1" --data-binary "@$data" "$CONTROLLER_URL$2";else curl -sSf --connect-timeout 3 -H "Authorization: Bearer $CONTROLLER_SECRET" -X "$1" "$CONTROLLER_URL$2";fi
 else
  if [ -n "$data" ];then curl -sSf --connect-timeout 3 -H 'Content-Type: application/json' -X "$1" --data-binary "@$data" "$CONTROLLER_URL$2";else curl -sSf --connect-timeout 3 -X "$1" "$CONTROLLER_URL$2";fi
 fi
}
controller_init(){
 CONTROLLER_KIND='';CONTROLLER_AUTH_FAILED=no
 CONTROLLER_SOCKET=$(scalar external-controller-unix "$RUNTIME_CONFIG")
 [ -n "$CONTROLLER_SOCKET" ]||CONTROLLER_SOCKET=$(scalar external-controller-unix "$BASE_CONFIG")
 if [ -n "$CONTROLLER_SOCKET" ]&&curl -sf --connect-timeout 2 --unix-socket "$CONTROLLER_SOCKET" http://localhost/version>/dev/null;then CONTROLLER_KIND=unix;return 0;fi
 CONTROLLER_URL=$(scalar external-controller "$RUNTIME_CONFIG")
 [ -n "$CONTROLLER_URL" ]||CONTROLLER_URL=$(scalar external-controller "$BASE_CONFIG")
 case "$CONTROLLER_URL" in http*) ;; '')return 1;; *)CONTROLLER_URL="http://$CONTROLLER_URL";;esac
 CONTROLLER_SECRET="${CLASH_ENTRY_CONTROLLER_SECRET:-set-your-secret}"
 local code
 code=$(curl -sS --connect-timeout 3 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $CONTROLLER_SECRET" "$CONTROLLER_URL/version" 2>/dev/null)||return 1
 case "$code" in 2??)CONTROLLER_KIND=tcp;return 0;;401|403)CONTROLLER_AUTH_FAILED=yes;;esac
 return 1
}
controller_error(){ [ "$CONTROLLER_AUTH_FAILED" = yes ]&&die 'Mihomo控制接口认证失败；请检查控制接口密钥，未修改配置';die 'Mihomo控制接口不可连接；未修改配置'; }
request(){ if [ "$CONTROLLER_KIND" = unix ];then if [ -n "${3:-}" ];then curl -sSf --connect-timeout 3 --unix-socket "$CONTROLLER_SOCKET" -H 'Content-Type: application/json' -X "$1" --data-binary "@$3" "http://localhost$2";else curl -sSf --connect-timeout 3 --unix-socket "$CONTROLLER_SOCKET" -X "$1" "http://localhost$2";fi;else tcp_req "$@";fi; }
reload(){ ruby --disable-gems -rjson -e 'print JSON.generate({"payload"=>File.read(ARGV[0])})' "$1">"$2";request PUT '/configs?force=true' "$2">/dev/null&&request GET /configs>/dev/null; }
smoke(){ local port code;port=$(scalar mixed-port "$RUNTIME_CONFIG");[ -n "$port" ]||port=7897;code=$(curl --silent --output /dev/null --write-out '%{http_code}' --connect-timeout 8 --max-time 15 --proxy "http://127.0.0.1:$port" https://www.google.com/generate_204||true);case "$code" in 2*|3*)return;;*)return 1;;esac; }
restore(){ local t="$2.restore.$$";cp "$1" "$t";chmod --reference="$2" "$t" 2>/dev/null||true;mv "$t" "$2"; }
new_backup(){ local stamp backup suffix=0;stamp=$(date '+%Y%m%d-%H%M%S');backup="$BACKUP_ROOT/$stamp";while [ -e "$backup" ];do suffix=$((suffix+1));backup="$BACKUP_ROOT/$stamp-$suffix";done;mkdir -p "$backup";chmod 700 "$BACKUP_ROOT" "$backup" 2>/dev/null||true;printf '%s\n' "$backup"; }

apply_ip(){
 local ip=${1:-} meta uid name raw script sp domain old oldd backup manifest work changed payload fail=0
 [ -n "$ip" ]||die "用法：$0 apply <IPv4>";is_ipv4 "$ip"||die "非法 IPv4：$ip";validate "$ip";need curl;check_files;controller_init||controller_error
 meta=$(current_profile);IFS="$TAB" read -r uid name raw script<<<"$meta";sp="$APP_DIR/profiles/$script";[ -f "$sp" ]||die '脚本覆写不存在';safe_script "$sp"||die '当前订阅脚本已有自定义逻辑，拒绝覆盖';domain=$(rv '# domain');old=$(managed pinnedIp "$sp");oldd=$(managed domain "$sp");[ "$old" = "$ip" ]&&[ "$oldd" = "$domain" ]&&{ log "已经锁定 $domain -> ${ip}，无需重复写入";return; }
 backup=$(new_backup);cp "$sp" "$backup/script.js";cp "$RUNTIME_CONFIG" "$backup/clash-verge.yaml";manifest="$backup/manifest.tsv";printf 'script\t%s\tscript.js\nruntime\t%s\tclash-verge.yaml\n' "$sp" "$RUNTIME_CONFIG">"$manifest"
 work=$(mktemp -d "${TMPDIR:-/tmp}/entry-apply.XXXXXX");changed="$work/config";payload="$work/payload";transform "$RUNTIME_CONFIG" "$changed" "$domain" "$ip" "$old";write_script "$sp" "$domain" "$ip"||fail=1;[ "$fail" -ne 0 ]||restore "$changed" "$RUNTIME_CONFIG"||fail=1;[ "$fail" -ne 0 ]||reload "$RUNTIME_CONFIG" "$payload"||fail=1;[ "$fail" -ne 0 ]||smoke||fail=1
 if [ "$fail" -ne 0 ];then restore "$backup/script.js" "$sp"||true;restore "$backup/clash-verge.yaml" "$RUNTIME_CONFIG"||true;reload "$RUNTIME_CONFIG" "$payload">/dev/null 2>&1||true;rm -rf "$work";die '应用失败，文件已恢复';fi
 printf '%s\n' "$backup">"$CURRENT_BACKUP";chmod 600 "$CURRENT_BACKUP" 2>/dev/null||true;rm -rf "$work";log "已锁定当前订阅：$domain -> $ip";log 'Mihomo已重载，本地代理验证通过。';log "备份：$backup"
}
reset_lock(){
 local meta uid name raw script sp domain ip backup manifest work changed payload fail=0
 need curl;check_files;meta=$(current_profile)||die '无法定位当前订阅';IFS="$TAB" read -r uid name raw script<<<"$meta";sp="$APP_DIR/profiles/$script";[ -f "$sp" ]||die '脚本覆写不存在'
 if ! grep -qF "$MANAGED_BEGIN" "$sp";then log '当前订阅没有由 clash-entry-ip.sh 创建的入口锁定，无需恢复。';return;fi
 domain=$(managed domain "$sp");ip=$(managed pinnedIp "$sp");[ -n "$domain" ]&&[ -n "$ip" ]&&is_ipv4 "$ip"||die '受管脚本内容不完整，未修改配置';controller_init||controller_error
 backup=$(new_backup);cp "$sp" "$backup/script.js";cp "$RUNTIME_CONFIG" "$backup/clash-verge.yaml";manifest="$backup/manifest.tsv";printf 'script\t%s\tscript.js\nruntime\t%s\tclash-verge.yaml\n' "$sp" "$RUNTIME_CONFIG">"$manifest"
 work=$(mktemp -d "${TMPDIR:-/tmp}/entry-reset.XXXXXX");changed="$work/config";payload="$work/payload";reset_transform "$RUNTIME_CONFIG" "$changed" "$ip" "$domain"||fail=1;[ "$fail" -ne 0 ]||write_passthrough "$sp"||fail=1;[ "$fail" -ne 0 ]||restore "$changed" "$RUNTIME_CONFIG"||fail=1;[ "$fail" -ne 0 ]||reload "$RUNTIME_CONFIG" "$payload"||fail=1;[ "$fail" -ne 0 ]||smoke||fail=1
 if [ "$fail" -ne 0 ];then restore "$backup/script.js" "$sp"||true;restore "$backup/clash-verge.yaml" "$RUNTIME_CONFIG"||true;reload "$RUNTIME_CONFIG" "$payload">/dev/null 2>&1||true;rm -rf "$work";die '恢复失败，文件已还原';fi
 printf '%s\n' "$backup">"$CURRENT_BACKUP";chmod 600 "$CURRENT_BACKUP" 2>/dev/null||true;rm -rf "$work";log "已恢复当前订阅的原始入口：$domain";log 'Mihomo已重载，本地代理验证通过。';log "备份：$backup"
}
health_check(){
 local notify=${1:-no} lock domain ip raw failures status recommended signature oldsig oldtime oldstatus oldip rc success total
 need curl;need nc;need ruby;safe_dirs
 positive_int "$CONNECTIVITY_TIMEOUT"||die 'CLASH_ENTRY_CONNECTIVITY_TIMEOUT 必须是正整数';positive_int "$FAIL_THRESHOLD"||die 'CLASH_ENTRY_FAIL_THRESHOLD 必须是正整数'
 lock=$(current_lock)||die '当前订阅尚未锁定入口 IP，请先执行 diagnose 和 apply'
 IFS="$TAB" read -r domain ip raw<<<"$lock";failures=$(state_value consecutive_failures);failures=${failures:-0};oldsig=$(state_value notified_signature);oldtime=$(state_value notification_at);oldstatus=$(state_value status);oldip=$(state_value current_ip)
 case "$failures" in ''|*[!0-9]*)failures=0;;esac
 if [ -n "$oldip" ]&&[ "$oldip" != "$ip" ];then failures=0;oldsig='';oldtime='';oldstatus='';fi
 if connectivity_check;then rc=0;else rc=$?;fi;success=$CONNECTIVITY_SUCCESS;total=$CONNECTIVITY_TOTAL
 if [ "$rc" -ne 0 ];then
  [ "$rc" -eq 2 ]&&status=internet_uncertain||status=internet_down
  write_monitor_state "$status" "$success" "$total" "$ip" "$failures" "$(state_value recommended_ip)" "$oldsig" "$oldtime"
  log "健康状态：${status}（国内站点可达 ${success}/${total}，未判断入口 IP）";return 0
 fi
 if quick_entry_check "$ip" "$domain" "$raw";then
  write_monitor_state healthy "$success" "$total" "$ip" 0 '' '' ''
  log "健康状态：healthy（互联网可达 ${success}/${total}，入口 ${ip} 正常）";return 0
 fi
 failures=$((failures+1));status=entry_suspected;recommended='';signature=''
 if [ "$failures" -ge "$FAIL_THRESHOLD" ];then
  status=entry_down
  if [ "$oldstatus" = entry_down ]&&[ "$oldip" = "$ip" ]&&[ -n "$(state_value recommended_ip)" ];then recommended=$(state_value recommended_ip);else
   diagnose >/dev/null
   [ -f "$LATEST_REPORT" ]&&[ "$(rv '# status')" = testable ]&&recommended=$(recommended_other "$ip")
  fi
  if [ -n "$recommended" ];then
   signature="$ip->$recommended"
   if [ "$notify" = yes ]&&[ "$signature" != "$oldsig" ];then send_notification "$ip" "$recommended";oldtime=$(date '+%Y-%m-%d %H:%M:%S %z');oldsig=$signature;fi
  fi
 fi
 write_monitor_state "$status" "$success" "$total" "$ip" "$failures" "$recommended" "$oldsig" "$oldtime"
 log "健康状态：${status}（互联网可达 ${success}/${total}，入口连续失败 ${failures} 次，推荐=${recommended:-无}）"
}
switch_ip(){
 local lock domain current raw recommended answer rc
 need curl;need ruby;need dig;need nc
 lock=$(current_lock)||die '当前订阅尚未锁定入口 IP，请先执行 diagnose 和 apply';IFS="$TAB" read -r domain current raw<<<"$lock"
 if connectivity_check;then rc=0;else rc=$?;fi
 [ "$rc" -eq 0 ]||{ [ "$rc" -eq 2 ]&&die '互联网状态不确定（仅一个国内站点可达），拒绝切换'||die '互联网不可达，拒绝切换'; }
 diagnose
 [ "$(rv '# status')" = testable ]||die '严格诊断没有生成可应用的候选报告'
 recommended=$(recommended_other "$current")
 [ -n "$recommended" ]||{ log "当前 IP ${current} 已经是最优选择，无需切换。";return 0; }
 printf '建议切换：%s -> %s。确认应用？[y/N] ' "$current" "$recommended"
 IFS= read -r answer||answer=''
 case "$answer" in y|Y|yes|YES|是) ;;*)log '已取消，未修改配置。';return 0;;esac
 apply_ip "$recommended"
 write_monitor_state healthy "$CONNECTIVITY_SUCCESS" "$CONNECTIVITY_TOTAL" "$recommended" 0 '' '' ''
}
xml_escape(){ printf '%s' "$1"|sed 's/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g;s/"/\&quot;/g;s/'"'"'/\&apos;/g'; }
monitor_install(){
 local tmp uid label script project app state reports backups urls timeout interval threshold logf errf
 need launchctl;safe_dirs;mkdir -p "$LAUNCH_AGENT_DIR";chmod 700 "$LAUNCH_AGENT_DIR" 2>/dev/null||true
 positive_int "$MONITOR_INTERVAL"||die 'CLASH_ENTRY_MONITOR_INTERVAL 必须是正整数';positive_int "$CONNECTIVITY_TIMEOUT"||die 'CLASH_ENTRY_CONNECTIVITY_TIMEOUT 必须是正整数';positive_int "$FAIL_THRESHOLD"||die 'CLASH_ENTRY_FAIL_THRESHOLD 必须是正整数'
 uid=$(id -u);label=$(xml_escape "$MONITOR_LABEL");script=$(xml_escape "$PROJECT_DIR/clash-entry-ip.sh");project=$(xml_escape "$PROJECT_DIR");app=$(xml_escape "$APP_DIR");state=$(xml_escape "$STATE_DIR");reports=$(xml_escape "$REPORT_DIR");backups=$(xml_escape "$BACKUP_ROOT");urls=$(xml_escape "$CONNECTIVITY_URLS");timeout=$(xml_escape "$CONNECTIVITY_TIMEOUT");interval=$(xml_escape "$MONITOR_INTERVAL");threshold=$(xml_escape "$FAIL_THRESHOLD");logf=$(xml_escape "$MONITOR_LOG");errf=$(xml_escape "$MONITOR_ERROR_LOG")
 tmp="$MONITOR_PLIST.tmp.$$"
 cat >"$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/usr/bin/env</string><string>CLASH_APP_DIR=$app</string><string>CLASH_ENTRY_STATE_DIR=$state</string><string>CLASH_ENTRY_REPORT_DIR=$reports</string><string>CLASH_ENTRY_BACKUP_DIR=$backups</string><string>CLASH_ENTRY_CONNECTIVITY_URLS=$urls</string><string>CLASH_ENTRY_CONNECTIVITY_TIMEOUT=$timeout</string><string>CLASH_ENTRY_FAIL_THRESHOLD=$threshold</string><string>$script</string><string>monitor</string><string>__check</string></array>
<key>WorkingDirectory</key><string>$project</string>
<key>RunAtLoad</key><true/><key>StartInterval</key><integer>$interval</integer>
<key>StandardOutPath</key><string>$logf</string><key>StandardErrorPath</key><string>$errf</string>
</dict></plist>
EOF
 launchctl bootout "gui/$uid/$MONITOR_LABEL">/dev/null 2>&1||true
 mv "$tmp" "$MONITOR_PLIST";chmod 600 "$MONITOR_PLIST" 2>/dev/null||true
 if ! launchctl bootstrap "gui/$uid" "$MONITOR_PLIST";then rm -f "$MONITOR_PLIST";die '后台监测安装失败';fi
 log "后台监测已安装：每 ${MONITOR_INTERVAL} 秒检查一次";log "LaunchAgent：$MONITOR_PLIST"
}
monitor_status(){
 local loaded=no uid
 uid=$(id -u);command -v launchctl>/dev/null 2>&1&&launchctl print "gui/$uid/$MONITOR_LABEL">/dev/null 2>&1&&loaded=yes
 log "后台监测：$([ "$loaded" = yes ]&&printf '运行中'||printf '未运行')";log "检查间隔：${MONITOR_INTERVAL} 秒";log "LaunchAgent：$([ -f "$MONITOR_PLIST" ]&&printf '已安装'||printf '未安装')"
 if [ -f "$MONITOR_STATE" ];then
  log "最近检查：$(state_value checked_at)";log "健康状态：$(state_value status)";log "互联网基线：$(state_value internet_success)/$(state_value internet_total)";log "当前 IP：$(state_value current_ip)";log "连续失败：$(state_value consecutive_failures) 次";log "推荐备选：$(state_value recommended_ip)";log "最近通知：$(state_value notification_at)"
 else log '最近检查：无';fi
 log "日志：$MONITOR_LOG"
}
monitor_uninstall(){
 local uid;uid=$(id -u);command -v launchctl>/dev/null 2>&1&&launchctl bootout "gui/$uid/$MONITOR_LABEL">/dev/null 2>&1||true
 if [ -f "$MONITOR_PLIST" ];then rm -f "$MONITOR_PLIST";log '后台监测已停止并移除；历史状态和日志已保留。';else log '后台监测未安装。';fi
}
monitor_cmd(){ case "${1:-}" in install)monitor_install;;status)monitor_status;;uninstall)monitor_uninstall;;__check)health_check yes;;*)die "用法：$0 monitor <install|status|uninstall>";;esac; }
status(){
 check_files
 local meta uid name raw script sp ip d
 meta=$(current_profile)||die '无法定位当前订阅';IFS="$TAB" read -r uid name raw script<<<"$meta"
 sp="$APP_DIR/profiles/$script";ip=$(managed pinnedIp "$sp");d=$(managed domain "$sp")
 log "当前订阅：${name:-$uid}（${uid}）";log "原始配置：$raw"
 if [ -n "$ip" ];then log "入口锁定：$d -> $ip";else log '入口锁定：未锁定';fi
 if controller_init;then log "Mihomo控制接口：可用（${CONTROLLER_KIND}）";elif [ "$CONTROLLER_AUTH_FAILED" = yes ];then log 'Mihomo控制接口：认证失败';else log 'Mihomo控制接口：不可用';fi
 if [ -f "$LATEST_REPORT" ];then log "最近报告：$(rv '# status')，订阅=$(rv '# profile_name')，域名=$(rv '# domain')，原因=$(rv '# skip_reason')";else log '最近报告：无';fi
 if [ -f "$MONITOR_STATE" ];then log "后台健康：$(state_value status)，连续失败=$(state_value consecutive_failures)，推荐=$(state_value recommended_ip)";else log '后台健康：无';fi
 return 0
}
rollback(){ need curl;[ -f "$CURRENT_BACKUP" ]||die '没有可回滚的成功应用';local b m k d f w;b=$(cat "$CURRENT_BACKUP");m="$b/manifest.tsv";[ -f "$m" ]||die '备份清单不存在';controller_init||controller_error;while IFS="$TAB" read -r k d f;do case "$k" in script|runtime)restore "$b/$f" "$d"||die "恢复失败：$d";;esac;done<"$m";w=$(mktemp -d "${TMPDIR:-/tmp}/entry-rollback.XXXXXX");reload "$RUNTIME_CONFIG" "$w/payload"||die '文件已恢复，但 Mihomo重载失败';rm -rf "$w";mv "$CURRENT_BACKUP" "$b/rolled-back-at-$(date '+%Y%m%d-%H%M%S')";log "已恢复：$b"; }
usage(){ printf '用法：\n  %s diagnose\n  %s apply <IPv4>\n  %s health\n  %s switch\n  %s monitor <install|status|uninstall>\n  %s reset\n  %s status\n  %s rollback\n' "$0" "$0" "$0" "$0" "$0" "$0" "$0" "$0"; }
case "${1:-}" in diagnose)diagnose;;apply)apply_ip "${2:-}";;health)health_check no;;switch)switch_ip;;monitor)monitor_cmd "${2:-}";;reset)reset_lock;;status)status;;rollback)rollback;;__probe)CONNECT_TIMEOUT="${CLASH_ENTRY_CONNECT_TIMEOUT:-3}";probe "${2:-}" "${3:-}">>"${CLASH_ENTRY_RESULTS_FILE:?}";;help|-h|--help|'')usage;;*)usage>&2;exit 1;;esac
