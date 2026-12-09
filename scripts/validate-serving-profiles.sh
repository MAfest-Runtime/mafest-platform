#!/bin/sh
# 서빙 프로필의 렌더 결과를 검사한다. 클러스터에 접속하지 않고 모델도 내려받지 않는다.
#
# 다운로드 Job과 vLLM은 따로 적용하므로 서로 다른 모델을 가리켜도 적용 시점에는 오류가 나지 않는다.
# 그 어긋남은 vLLM이 기동하지 못할 때에야 드러나고, Recreate라서 그때는 기존 Pod도 이미 내려가 있다.
#
# root를 스크립트 위치 기준으로 구한다. scripts/test-serving-profiles.sh가 복사본을 검사할 때 쓴다.
set -eu

for tool in kubectl ruby mktemp; do
  command -v "$tool" >/dev/null 2>&1 || { echo "필요한 도구가 없습니다: $tool" >&2; exit 1; }
done

repo_dir=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
render_dir=$(mktemp -d "${TMPDIR:-/tmp}/serving-profiles.XXXXXX")
trap 'rm -rf "$render_dir"' EXIT HUP INT TERM

overlays="$repo_dir/kustomize/overlays"
kubectl kustomize "$overlays/prod/persona-vllm" >"$render_dir/fp8-serving.yaml"
kubectl kustomize "$overlays/prod/persona-model-seed-qwen3-4b-fp8" >"$render_dir/fp8-seed.yaml"
kubectl kustomize "$overlays/exp/persona-vllm-bf16" >"$render_dir/bf16-serving.yaml"
kubectl kustomize "$overlays/prod/persona-model-cache" >"$render_dir/bf16-seed.yaml"
kubectl kustomize "$overlays/prod/mafest-app" >"$render_dir/app.yaml"
kubectl kustomize "$overlays/prod/gpu-runtime" >"$render_dir/runtime.yaml"
kubectl kustomize "$overlays/bench/environment" >"$render_dir/bench-environment.yaml"
kubectl kustomize "$overlays/bench/load-generator" >"$render_dir/bench-load.yaml"
kubectl kustomize "$overlays/bench/quality-eval" >"$render_dir/bench-eval.yaml"
# 측정 프로필은 serving-<모델>과 seed-<모델>이 한 쌍이다. 새 모델을 더해도 검사에서 빠지지 않게 찾아서 돈다.
# 2차 프로필(serving-<모델>-ngram)은 같은 모델을 쓰므로 1차의 seed-<모델>과 짝짓는다.
bench_profiles=''
for serving_dir in "$overlays"/bench/serving-*; do
  profile=${serving_dir##*/serving-}
  kubectl kustomize "$serving_dir" >"$render_dir/bench-$profile-serving.yaml"
  kubectl kustomize "$overlays/bench/seed-${profile%-ngram}" >"$render_dir/bench-$profile-seed.yaml"
  bench_profiles="$bench_profiles bench-$profile"
done

# 프로필 이름에는 공백이 없으므로 bench_profiles를 나눠 넘긴다.
# shellcheck disable=SC2086
ruby -ryaml -rjson -rdigest - "$render_dir" "$repo_dir/argocd" $bench_profiles <<'RUBY'
# encoding: utf-8
Encoding.default_external = Encoding::UTF_8
render_dir, argocd_dir, *bench_profiles = ARGV

def find_resource(path, kind, name = nil)
  found = YAML.load_stream(File.read(path)).compact.select do |item|
    item["kind"] == kind && (name.nil? || item.dig("metadata", "name") == name)
  end
  raise "#{File.basename(path)}: #{kind} #{name}이 정확히 1개여야 한다(실제 #{found.length}개)" unless found.length == 1
  found.first
end

def container(pod_spec, group, name)
  pod_spec.fetch(group).find { |item| item["name"] == name } || raise("컨테이너가 없다: #{name}")
end

# kubelet처럼 위에서 아래로 env를 펼친다. 앞에서 정의하지 않은 $(이름)은 그대로 남는다.
def expand(text, env)
  text.gsub(/\$\(([A-Za-z_][A-Za-z0-9_]*)\)/) { env.fetch(Regexp.last_match(1), Regexp.last_match(0)) }
end

def resolved_env(item)
  item.fetch("env", []).each_with_object({}) do |entry, env|
    env[entry.fetch("name")] = expand(entry["value"].to_s, env)
  end
end

def option_value(command, option)
  positions = command.each_index.select { |index| command[index] == option }
  raise "#{option}은 정확히 한 번 있어야 한다" unless positions.length == 1
  command.fetch(positions.first + 1)
end

GPU_POOL = { "personaruntime.xyz/node-pool" => "gpu" }.freeze
# 두 GPU 노드가 조인할 때 받는 label과 taint. 측정용 노드도 RuntimeClass·device plugin이 고르는 풀 label을 갖는다.
SERVING_NODE = { labels: GPU_POOL, taint: "gpu-serving" }.freeze
BENCH_NODE = { labels: GPU_POOL.merge("personaruntime.xyz/gpu-role" => "bench"), taint: "gpu-bench" }.freeze
RUNTIME_CLASS = find_resource("#{render_dir}/runtime.yaml", "RuntimeClass", "nvidia").fetch("scheduling")

# RuntimeClass를 쓰는 Pod에는 API 서버가 nodeSelector와 toleration을 더한다. 선언만 보면 막힌 것 같아도 실제로는
# 운영 taint를 허용하게 되므로 합친 값으로 판단한다.
def schedulable?(pod, node)
  added = pod["runtimeClassName"] == "nvidia" ? RUNTIME_CLASS : {}
  selector = pod.fetch("nodeSelector", {}).merge(added.fetch("nodeSelector", {}))
  tolerations = pod.fetch("tolerations", []) + added.fetch("tolerations", [])
  selector.all? { |key, value| node[:labels][key] == value } && tolerations.any? do |item|
    [nil, "personaruntime.xyz/dedicated"].include?(item["key"]) &&
      (item["operator"] == "Exists" || item["value"] == node[:taint]) &&
      [nil, "NoSchedule"].include?(item["effect"])
  end
end

served_names = {}
(%w[fp8 bf16] + bench_profiles).each do |profile|
  pod = find_resource("#{render_dir}/#{profile}-serving.yaml", "Deployment").dig("spec", "template", "spec")
  vllm = container(pod, "containers", "vllm")
  check = container(pod, "initContainers", "verify-model-cache")
  seed_pod = find_resource("#{render_dir}/#{profile}-seed.yaml", "Job").dig("spec", "template", "spec")
  seed = container(seed_pod, "containers", "seed")

  own_node, other_node = bench_profiles.include?(profile) ? [BENCH_NODE, SERVING_NODE] : [SERVING_NODE, BENCH_NODE]
  { "vLLM" => pod, "다운로드 Job" => seed_pod }.each do |name, spec|
    raise "#{profile}: #{name}이 자기 GPU 노드에 배치될 수 없다" unless schedulable?(spec, own_node)
    raise "#{profile}: #{name}이 다른 용도의 GPU 노드에 배치될 수 있다" if schedulable?(spec, other_node)
  end

  seed_env = resolved_env(seed)
  model_id, revision = seed_env.values_at("MODEL_ID", "MODEL_REVISION")
  raise "#{profile}: revision은 40자리 commit hash여야 한다: #{revision}" unless revision =~ /\A[0-9a-f]{40}\z/

  model_path = "#{seed_env.fetch('TARGET_DIR')}/#{model_id}/#{revision}"
  command = (vllm.fetch("command") + vllm.fetch("args")).map { |text| expand(text, resolved_env(vllm)) }
  raise "#{profile}: 다운로드 모델과 서빙 모델이 다르다: #{model_path} != #{command[2]}" unless command[2] == model_path

  check_env = resolved_env(check)
  raise "#{profile}: 시작 전 확인이 서빙 모델과 다른 모델을 본다" unless
    check_env.values_at("MODEL_ID", "MODEL_REVISION", "MODEL_PATH") == [model_id, revision, model_path]

  unresolved = command.grep(/\$\(|set-by-serving-profile/)
  raise "#{profile}: 프로필이 채우지 않은 값이 있다: #{unresolved}" unless unresolved.empty?
  [vllm, check, seed].each do |item|
    raise "#{profile}: 이미지는 digest로 고정한다: #{item['image']}" unless item["image"] =~ /@sha256:[0-9a-f]{64}\z/
  end

  # 문맥 상한이 없으면 모델 기본값으로 KV cache를 잡다가 L4에서 기동하지 못한다. engineArgs가 통째로 빠진
  # 경우와 인자 이름·값의 짝이 깨진 경우도 여기서 걸린다.
  context = option_value(command, "--max-model-len")
  raise "#{profile}: --max-model-len 값이 숫자가 아니다: #{context}" unless context =~ /\A[1-9][0-9]*\z/
  served_names[profile] = option_value(command, "--served-model-name")
end

# 운영과 BF16은 운영 API가 부르는 이름을 유지해야 한다. 다르면 전환이나 되돌리기 직후 API가 404를 받는다.
api = find_resource("#{render_dir}/app.yaml", "Deployment", "mafest-api").dig("spec", "template", "spec")
api_model = resolved_env(container(api, "containers", "api"))["MAFEST_LLM_MODEL"]
%w[fp8 bf16].each do |profile|
  name = served_names.fetch(profile)
  raise "#{profile}: 노출 이름이 API의 MAFEST_LLM_MODEL과 다르다: #{name} != #{api_model}" unless name == api_model
end

# ── 측정 환경 ────────────────────────────────────────────────────────────────
# 측정 결과와 지표는 노출 이름으로 모델을 구분한다.
raise "측정 프로필의 노출 이름이 서로 겹치거나 운영과 같다" unless
  (served_names.values_at(*bench_profiles) + [api_model]).uniq.length == bench_profiles.length + 1

# 1차 비교는 모델만 바꾼다. 엔진 인자가 다르면 결과 차이가 모델 때문인지 설정 때문인지 알 수 없다.
# 모델 하나가 이 조건으로 기동하지 못해 인자를 바꿀 때는 그 사실을 결과에 남기고 이 검사도 함께 고친다.
# 2차(속도) 프로필은 이름이 -ngram으로 끝나고, 1차 인자에 n-gram 추측 디코딩 한 쌍만 더한다.
bench_args = bench_profiles.to_h do |profile|
  vllm = container(find_resource("#{render_dir}/#{profile}-serving.yaml", "Deployment").dig("spec", "template", "spec"),
                   "containers", "vllm")
  [profile, vllm.fetch("args")]
end
first_stage_args, second_stage_args = bench_args.partition { |profile, _| !profile.end_with?("-ngram") }.map(&:to_h)
unless first_stage_args.values.uniq.length <= 1
  raise "측정 프로필의 엔진 인자가 서로 다르다: #{first_stage_args.map { |profile, args| "#{profile}=#{args}" }.join(' / ')}"
end
raise "1차 비교 프로필은 n-gram 추측 디코딩을 끈다" if first_stage_args.values.flatten.include?("--speculative-config")
second_stage_args.each do |profile, args|
  base_profile = profile.delete_suffix("-ngram")
  raise "#{profile}: 같은 모델의 1차 프로필(#{base_profile})이 없다" unless first_stage_args.key?(base_profile)
  position = args.index("--speculative-config")
  raise "#{profile}: 2차 프로필은 1차 인자에 --speculative-config 한 쌍만 더한다" unless
    position && args.dup.tap { |rest| rest.slice!(position, 2) } == first_stage_args[base_profile] &&
    JSON.parse(args.fetch(position + 1))["method"] == "ngram"
end

production_image = container(find_resource("#{render_dir}/fp8-serving.yaml", "Deployment").dig("spec", "template", "spec"),
                             "containers", "vllm").fetch("image")
bench_profiles.each do |profile|
  %w[serving seed].each do |part|
    YAML.load_stream(File.read("#{render_dir}/#{profile}-#{part}.yaml")).compact.each do |item|
      raise "#{profile}: #{item['kind']}가 persona-bench 밖에 있다" unless item.dig("metadata", "namespace") == "persona-bench"
    end
  end
  deployment = find_resource("#{render_dir}/#{profile}-serving.yaml", "Deployment")
  # 같은 이름을 쓰면 다음 프로필이 앞 프로필을 대체한다. 이름이 다르면 두 vLLM이 GPU 한 장을 다툰다.
  raise "#{profile}: 측정용 vLLM은 persona-vllm 하나를 바꿔 가며 쓴다" unless
    deployment.dig("metadata", "name") == "persona-vllm" && deployment.dig("spec", "replicas") == 1 &&
    deployment.dig("spec", "strategy", "type") == "Recreate"
  vllm = container(deployment.dig("spec", "template", "spec"), "containers", "vllm")
  raise "#{profile}: vLLM 이미지가 운영과 다르다" unless vllm["image"] == production_image
end

environment = YAML.load_stream(File.read("#{render_dir}/bench-environment.yaml")).compact
raise "측정 환경에 persona-bench 밖의 자원이 있다" unless environment.all? do |item|
  (item["kind"] == "Namespace" ? item.dig("metadata", "name") : item.dig("metadata", "namespace")) == "persona-bench"
end
raise "측정 환경에 모델 볼륨이 없다" unless environment.any? { |item| item["kind"] == "PersistentVolumeClaim" }

policies = environment.select { |item| %w[NetworkPolicy CiliumNetworkPolicy].include?(item["kind"]) }
raise "persona-bench에 ingress·egress 기본 차단이 없다" unless policies.any? do |item|
  item.dig("spec", "podSelector") == {} && item.dig("spec", "policyTypes").to_a.sort == %w[Egress Ingress] &&
  !item["spec"].key?("ingress") && !item["spec"].key?("egress")
end

# 정책은 더해지므로 파일별이 아니라 namespace 전체에서 열린 규칙을 본다.
VLLM_LABEL = { "app.kubernetes.io/name" => "persona-vllm" }.freeze
LOAD_LABEL = { "app.kubernetes.io/name" => "persona-bench-load" }.freeze
PROMETHEUS_PEER = {
  "namespaceSelector" => { "matchLabels" => { "kubernetes.io/metadata.name" => "monitoring" } },
  "podSelector" => { "matchLabels" => { "app.kubernetes.io/name" => "prometheus",
                                         "app.kubernetes.io/instance" => "monitoring-stack-kube-prom-prometheus" } },
}.freeze
LOAD_PEER = { "podSelector" => { "matchLabels" => LOAD_LABEL } }.freeze
VLLM_PORT = [{ "protocol" => "TCP", "port" => 8000 }].freeze

# 측정용 vLLM에 들어올 수 있는 것은 같은 namespace의 부하 생성 Pod와 Prometheus뿐이다. 다른 Pod에는 ingress가 없다.
policies.each do |item|
  rules = item["spec"]["ingress"].to_a
  next if rules.empty?
  name = item.dig("metadata", "name")
  raise "ingress는 측정용 vLLM에만 연다: #{name}" unless item.dig("spec", "podSelector", "matchLabels") == VLLM_LABEL
  rules.each do |rule|
    raise "측정용 vLLM ingress가 허용 대상 밖이다: #{name}" unless
      rule["from"].to_a.length == 1 && [PROMETHEUS_PEER, LOAD_PEER].include?(rule["from"].first) && rule["ports"] == VLLM_PORT
  end
end
fqdn_rules = []
policies.flat_map { |item| item["spec"]["egress"].to_a.map { |rule| [item, rule] } }.each do |item, rule|
  if rule.key?("toFQDNs")
    raise "외부 호스트는 다운로드 Job에만 연다" unless
      item.dig("spec", "endpointSelector", "matchLabels") == { "app.kubernetes.io/name" => "persona-vllm-model-seed" }
    fqdn_rules << rule
    next
  end
  # 부하 생성 Pod는 같은 namespace의 측정용 vLLM에만 나간다.
  if item.dig("spec", "podSelector", "matchLabels") == LOAD_LABEL &&
     rule["to"] == [{ "podSelector" => { "matchLabels" => VLLM_LABEL } }] && rule["ports"] == VLLM_PORT
    next
  end
  peers = rule["to"] || rule["toEndpoints"]
  ports = rule["ports"] || rule["toPorts"].to_a.flat_map { |entry| entry["ports"] }
  dns_only = peers.to_a.length == 1 && peers.first.to_s.include?("kube-system") && peers.first.to_s.include?("kube-dns") &&
             ports.to_a.any? && ports.all? { |port| port["port"].to_s == "53" }
  raise "DNS와 모델 저장소 말고 열린 egress가 있다: #{item.dig('metadata', 'name')}" unless dns_only
end
raise "다운로드 Job이 쓸 모델 저장소 규칙이 정확히 1개여야 한다" unless fqdn_rules.length == 1
fqdn_rules.each do |rule|
  raise "외부 호스트에 와일드카드를 쓰지 않는다" unless rule["toFQDNs"].all? { |host| host.keys == ["matchName"] && !host["matchName"].include?("*") }
  raise "외부 호스트는 HTTPS(TCP 443)만 연다" unless
    rule["toPorts"].to_a.flat_map { |entry| entry["ports"] } == [{ "port" => "443", "protocol" => "TCP" }]
end

# ── 부하 생성 Pod ────────────────────────────────────────────────────────────
load_job = find_resource("#{render_dir}/bench-load.yaml", "Job")
load_pod = load_job.dig("spec", "template", "spec")
raise "부하 생성 Pod가 persona-bench 밖에 있다" unless load_job.dig("metadata", "namespace") == "persona-bench"
raise "부하 생성 Pod label이 정책과 다르다" unless load_job.dig("spec", "template", "metadata", "labels").slice(*LOAD_LABEL.keys) == LOAD_LABEL
raise "부하 생성 Pod는 측정용 GPU 노드에만 배치된다" unless schedulable?(load_pod, BENCH_NODE) && !schedulable?(load_pod, SERVING_NODE)
load = container(load_pod, "containers", "load")
# GPU를 요청하지 않아도 NVIDIA RuntimeClass로 뜨면 장치가 보일 수 있다. vLLM 측정과 GPU를 다투지 않게 둘 다 막는다.
raise "부하 생성 Pod는 GPU를 쓰지 않는다" if load_pod.key?("runtimeClassName") ||
  load.dig("resources", "limits").to_h.key?("nvidia.com/gpu") || load.dig("resources", "requests").to_h.key?("nvidia.com/gpu")
raise "부하 생성 Pod는 vLLM과 같은 이미지를 쓴다" unless load["image"] == production_image
raise "부하 생성 Pod에 CPU·메모리 제한이 없다" unless %w[cpu memory].all? { |key| load.dig("resources", "limits", key) }
raise "부하 생성 Pod에 최대 실행 시간이 없다" unless load_job.dig("spec", "activeDeadlineSeconds").to_i.positive?

# ── 측정 지표 ────────────────────────────────────────────────────────────────
# 운영 vLLM 대시보드는 수집 대상 기본값이 전체라, 측정 지표가 같은 이름이면 운영 패널에 섞인다.
# 측정용 vLLM 지표는 이름을 bench_vllm:로 바꿔 수집하고, 측정 대시보드는 그 이름만 읽는다.
bench_serving = YAML.load_stream(File.read("#{render_dir}/bench-qwen3-4b-fp8-serving.yaml")).compact
monitor = bench_serving.find { |item| item["kind"] == "PodMonitor" } || raise("측정용 vLLM PodMonitor가 없다")
raise "측정용 PodMonitor는 persona-bench만 수집한다" unless monitor.dig("spec", "namespaceSelector", "matchNames") == ["persona-bench"]
raise "측정용 PodMonitor는 monitoring-stack이 고르는 label이 있어야 한다" unless monitor.dig("metadata", "labels", "release") == "monitoring-stack"
endpoint = monitor.dig("spec", "podMetricsEndpoints", 0)
renames = endpoint.fetch("metricRelabelings", []).select { |item| item["targetLabel"] == "__name__" }
raise "측정용 vLLM 지표 이름을 bench_vllm:로 바꾸지 않는다" unless renames.any? do |item|
  item["sourceLabels"] == ["__name__"] && item["regex"] == "vllm:(.*)" && item["replacement"] == "bench_vllm:$1"
end

# 측정 대시보드는 mafest-monitoring 정본의 사본이다. 직접 고치면 정본과 갈라지므로 기록한 해시와 같아야 한다.
copy_dir = File.join(argocd_dir, "..", "kustomize", "overlays", "bench", "environment")
recorded = File.readlines(File.join(copy_dir, "SOURCE.sha256"), chomp: true).to_h { |line| line.split("  ", 2).reverse }
raise "측정 대시보드 사본 목록(SOURCE.sha256)은 bench-vllm.json 하나다" unless recorded.keys == ["bench-vllm.json"]
raise "측정 대시보드 사본이 SOURCE.sha256과 다르다. mafest-monitoring에서 다시 내보낸다" unless
  Digest::SHA256.file(File.join(copy_dir, "bench-vllm.json")).hexdigest == recorded["bench-vllm.json"]

dashboard_map = environment.find { |item| item["kind"] == "ConfigMap" && item.dig("metadata", "labels", "grafana_dashboard") == "1" } ||
  raise("측정 대시보드 ConfigMap이 없다")
dashboard = JSON.parse(dashboard_map.fetch("data").values.first)
raise "측정 대시보드 UID가 운영 대시보드와 겹친다" unless dashboard["uid"] == "persona-bench-vllm"
expressions = []
walk = lambda do |node|
  case node
  when Hash then node.each { |key, value| %w[expr query definition].include?(key) && value.is_a?(String) ? expressions << value : walk.call(value) }
  when Array then node.each { |value| walk.call(value) }
  end
end
walk.call(dashboard)
raise "측정 대시보드에 쿼리가 없다" if expressions.empty?
leaked = expressions.reject { |text| text.include?("bench_vllm:") || text.include?('namespace="persona-bench"') }
raise "측정 대시보드가 운영 지표를 읽을 수 있다: #{leaked.first}" unless leaked.empty?
raise "측정 대시보드가 이름을 바꾸기 전 vLLM 지표를 읽는다" if expressions.any? { |text| text =~ /(^|[^_])vllm:/ }

# ── 정답표 평가 Pod ──────────────────────────────────────────────────────────
# 평가는 운영 API와 같은 설정으로 측정용 vLLM만 바꿔 부른다. 운영 API 선언이 바뀌었는데 평가 Pod가 옛 설정에
# 머물면 모델 차이가 아니라 설정 차이를 재게 되므로, 운영 API 렌더와 직접 비교한다.
EVAL_LABEL = { "app.kubernetes.io/name" => "mafest-eval" }.freeze
BENCH_VLLM_URL = "http://persona-vllm.persona-bench.svc.cluster.local:8000"
eval_resources = YAML.load_stream(File.read("#{render_dir}/bench-eval.yaml")).compact
eval_job = eval_resources.find { |item| item["kind"] == "Job" } || raise("정답표 평가 Job이 없다")
eval_pod = eval_job.dig("spec", "template", "spec")
eval_container = container(eval_pod, "containers", "eval")
api_spec = api
api_container = container(api_spec, "containers", "api")
raise "평가 Pod는 mafest-app namespace에 있다" unless eval_job.dig("metadata", "namespace") == "mafest-app"
eval_labels = eval_job.dig("spec", "template", "metadata", "labels")
raise "평가 Pod label이 정책과 다르다" unless eval_labels.slice(*EVAL_LABEL.keys) == EVAL_LABEL
api_service = find_resource("#{render_dir}/app.yaml", "Service", "mafest-api")
raise "평가 Pod가 운영 API Service의 대상이 된다" if api_service.dig("spec", "selector").all? { |key, value| eval_labels[key] == value }
raise "평가 Pod 이미지가 운영 API와 다르다" unless eval_container["image"] == api_container["image"]
raise "평가 Pod 배치가 운영 API와 다르다(홈 워커)" unless
  eval_pod["affinity"].to_s.include?("kubernetes.io/hostname") &&
  eval_pod.dig("affinity", "nodeAffinity") == api_spec.dig("affinity", "nodeAffinity")
overrides = { "MAFEST_LLM_BASE_URL" => BENCH_VLLM_URL, "MAFEST_LLM_MODEL" => served_names.fetch("bench-qwen3-4b-fp8") }
expected_env = api_container.fetch("env").map do |entry|
  overrides.key?(entry["name"]) ? { "name" => entry["name"], "value" => overrides[entry["name"]] } : entry
end
raise "평가 Pod 환경 변수가 운영 API와 다르다(LLM 주소·모델 이름만 바꾼다)" unless eval_container.fetch("env") == expected_env
raise "평가 Pod에 CPU·메모리 제한이 없다" unless %w[cpu memory].all? { |key| eval_container.dig("resources", "limits", key) }
raise "평가 Pod에 최대 실행 시간이 없다" unless eval_job.dig("spec", "activeDeadlineSeconds").to_i.positive?
raise "평가 Pod는 ServiceAccount token을 쓰지 않는다" unless eval_pod["automountServiceAccountToken"] == false
tmp = eval_pod.fetch("volumes").find { |item| item["name"] == "tmp" }
raise "정답표와 결과는 크기가 제한된 임시 볼륨에만 둔다" unless tmp && tmp.dig("emptyDir", "sizeLimit") &&
  eval_pod.fetch("volumes").all? { |item| item.key?("emptyDir") }

EVAL_PEER = { "namespaceSelector" => { "matchLabels" => { "kubernetes.io/metadata.name" => "mafest-app" } },
              "podSelector" => { "matchLabels" => EVAL_LABEL } }.freeze
eval_policies = eval_resources.select { |item| item["kind"] == "NetworkPolicy" }
raise "평가 정책 외의 자원이 섞여 있다" unless (eval_resources - eval_policies - [eval_job]).empty?
eval_policies.each do |item|
  name = item.dig("metadata", "name")
  case item.dig("metadata", "namespace")
  when "mafest-app"
    raise "mafest-app 쪽 정책은 평가 Pod의 egress만 연다: #{name}" unless
      item.dig("spec", "podSelector", "matchLabels") == EVAL_LABEL && item.dig("spec", "policyTypes") == ["Egress"]
    item.dig("spec", "egress").each do |rule|
      target = rule["to"].to_a
      dns = target.to_s.include?("kube-dns") && rule["ports"].all? { |port| port["port"] == 53 }
      db = target == [{ "namespaceSelector" => { "matchLabels" => { "kubernetes.io/metadata.name" => "mafest-data" } },
                        "podSelector" => { "matchLabels" => { "cnpg.io/cluster" => "mafest-db" } } }] &&
           rule["ports"] == [{ "protocol" => "TCP", "port" => 5432 }]
      bench = target == [{ "namespaceSelector" => { "matchLabels" => { "kubernetes.io/metadata.name" => "persona-bench" } },
                           "podSelector" => { "matchLabels" => VLLM_LABEL } }] && rule["ports"] == VLLM_PORT
      raise "평가 Pod egress는 DNS·DB·측정용 vLLM뿐이다: #{name}" unless dns || db || bench
    end
  when "mafest-data"
    raise "DB 쪽 정책은 평가 Pod의 5432 인입만 연다: #{name}" unless
      item.dig("spec", "podSelector", "matchLabels") == { "cnpg.io/cluster" => "mafest-db" } &&
      item.dig("spec", "ingress") == [{ "from" => [EVAL_PEER], "ports" => [{ "protocol" => "TCP", "port" => 5432 }] }]
  when "persona-bench"
    raise "측정용 vLLM 쪽 정책은 평가 Pod의 8000 인입만 연다: #{name}" unless
      item.dig("spec", "podSelector", "matchLabels") == VLLM_LABEL &&
      item.dig("spec", "ingress") == [{ "from" => [EVAL_PEER], "ports" => VLLM_PORT }]
  else
    raise "평가 정책이 예상 밖의 namespace에 있다: #{name}"
  end
end
raise "평가 정책은 mafest-app·mafest-data·persona-bench 세 곳에 하나씩이다" unless
  eval_policies.map { |item| item.dig("metadata", "namespace") }.sort == %w[mafest-app mafest-data persona-bench]

# 측정 자원은 회차마다 사람이 올리고 지운다. Argo가 소유하면 지운 자원이 다음 Sync 때 되살아난다.
Dir.glob("#{argocd_dir}/**/*.yaml").each do |path|
  raise "Argo 선언이 측정 환경을 가리킨다: #{File.basename(path)}" if File.read(path).include?("overlays/bench")
end

puts "서빙 프로필(#{served_names.keys.join('·')})과 측정 환경 렌더 검사 통과"
RUBY
