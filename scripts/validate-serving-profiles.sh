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

ruby -ryaml - "$render_dir" <<'RUBY'
# encoding: utf-8
Encoding.default_external = Encoding::UTF_8
render_dir = ARGV.fetch(0)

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

served_names = {}
%w[fp8 bf16].each do |profile|
  pod = find_resource("#{render_dir}/#{profile}-serving.yaml", "Deployment").dig("spec", "template", "spec")
  vllm = container(pod, "containers", "vllm")
  check = container(pod, "initContainers", "verify-model-cache")
  seed = container(find_resource("#{render_dir}/#{profile}-seed.yaml", "Job").dig("spec", "template", "spec"),
                   "containers", "seed")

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

# 두 프로필 모두 운영 API가 부르는 이름을 유지해야 한다. 다르면 전환이나 되돌리기 직후 API가 404를 받는다.
api = find_resource("#{render_dir}/app.yaml", "Deployment", "mafest-api").dig("spec", "template", "spec")
api_model = resolved_env(container(api, "containers", "api"))["MAFEST_LLM_MODEL"]
served_names.each do |profile, name|
  raise "#{profile}: 노출 이름이 API의 MAFEST_LLM_MODEL과 다르다: #{name} != #{api_model}" unless name == api_model
end

puts "서빙 프로필(fp8·bf16) 렌더 검사 통과"
RUBY
