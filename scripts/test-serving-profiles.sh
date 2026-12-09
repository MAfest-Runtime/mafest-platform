#!/bin/sh
# 서빙 프로필 검사가 결함을 실제로 잡는지, vLLM 시작 전 확인이 덜 준비된 모델을 막는지 본다.
# 복사본과 작은 합성 파일만 쓴다. 클러스터·GPU·실제 모델은 쓰지 않는다.
set -eu

for tool in kubectl ruby python3 mktemp cp sed grep; do
  command -v "$tool" >/dev/null 2>&1 || { echo "필요한 도구가 없습니다: $tool" >&2; exit 1; }
done

repo_dir=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/persona-serving-profiles.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM
log="$test_dir/result.log"

mkdir "$test_dir/scripts"
cp -R "$repo_dir/kustomize" "$repo_dir/argocd" "$test_dir/"
cp "$repo_dir/scripts/validate-serving-profiles.sh" "$test_dir/scripts/"

# $1 사례 이름, $2 기대 문구
assert_detected() {
  if sh "$test_dir/scripts/validate-serving-profiles.sh" >"$log" 2>&1; then
    echo "누락: $1 — 검사가 통과했다" >&2
    exit 1
  fi
  grep -qF "$2" "$log" || { echo "기대와 다른 이유로 실패했다: $1" >&2; cat "$log" >&2; exit 1; }
  echo "검출: $1"
}

# 결함이 없는 복사본이 먼저 통과해야 아래 실패를 결함 때문이라고 볼 수 있다.
sh "$test_dir/scripts/validate-serving-profiles.sh" >"$log" 2>&1 || { cat "$log" >&2; exit 1; }

# ── 측정 Pod의 역할 label 누락 ───────────────────────────────────────────────
# taint 허용은 그대로여도 RuntimeClass가 운영 taint 허용을 더하므로 운영 GPU 노드로 갈 수 있게 된다.
bench_node="$test_dir/kustomize/components/bench-node/kustomization.yaml"
cp "$bench_node" "$test_dir/bench-node.orig"
grep -v 'personaruntime.xyz/gpu-role: bench' "$test_dir/bench-node.orig" >"$bench_node"
assert_detected "측정 Pod의 역할 label 누락" "다른 용도의 GPU 노드에 배치될 수 있다"
cp "$test_dir/bench-node.orig" "$bench_node"

# ── 측정용 vLLM 접근 확대 ────────────────────────────────────────────────────
# 부하 생성 Pod 대신 다른 Pod가 측정용 vLLM을 부를 수 있게 된 상황이다.
load_policy="$test_dir/kustomize/overlays/bench/environment/network-policy-load.yaml"
cp "$load_policy" "$test_dir/load-policy.orig"
awk '!done && /app.kubernetes.io\/name: persona-bench-load/ { sub(/persona-bench-load/, "other-pod"); done = 1 } { print }' \
  "$test_dir/load-policy.orig" >"$load_policy"
assert_detected "측정용 vLLM ingress 대상 변경" "허용 대상 밖이다"
cp "$test_dir/load-policy.orig" "$load_policy"

# ── 측정 지표 이름 변경 누락 ──────────────────────────────────────────────────
# 이름을 바꾸지 않으면 운영 vLLM 대시보드에 측정 지표가 섞인다.
bench_monitor="$test_dir/kustomize/base/persona-bench/serving/podmonitor.yaml"
cp "$bench_monitor" "$test_dir/podmonitor.orig"
sed '/metricRelabelings:/,$d' "$test_dir/podmonitor.orig" >"$bench_monitor"
assert_detected "측정 지표 이름 변경 누락" "bench_vllm:로 바꾸지 않는다"
cp "$test_dir/podmonitor.orig" "$bench_monitor"

# ── 측정 대시보드 사본 직접 수정 ──────────────────────────────────────────────
# 정본(mafest-monitoring)을 거치지 않고 사본만 고치면 두 곳이 갈라진다.
bench_dashboard="$test_dir/kustomize/overlays/bench/environment/bench-vllm.json"
cp "$bench_dashboard" "$test_dir/bench-dashboard.orig"
sed 's/측정용 vLLM (모델 비교)/측정용 vLLM/' "$test_dir/bench-dashboard.orig" >"$bench_dashboard"
assert_detected "측정 대시보드 사본 직접 수정" "SOURCE.sha256과 다르다"
cp "$test_dir/bench-dashboard.orig" "$bench_dashboard"

# ── 평가 Pod 설정이 운영 API와 갈라짐 ─────────────────────────────────────────
# LLM 주소·모델 이름 말고 다른 값이 다르면 모델 차이가 아니라 설정 차이를 재게 된다.
eval_job="$test_dir/kustomize/overlays/bench/quality-eval/job.yaml"
cp "$eval_job" "$test_dir/eval-job.orig"
awk '/name: MAFEST_LLM_RETRIES/ { print; getline; sub(/value: .*/, "value: \"3\"") } { print }' \
  "$test_dir/eval-job.orig" >"$eval_job"
assert_detected "평가 Pod 환경 변수 변경" "운영 API와 다르다"
cp "$test_dir/eval-job.orig" "$eval_job"

# ── 평가 Pod가 운영 vLLM으로 나감 ─────────────────────────────────────────────
eval_policy="$test_dir/kustomize/overlays/bench/quality-eval/network-policy.yaml"
cp "$eval_policy" "$test_dir/eval-policy.orig"
sed 's/kubernetes.io\/metadata.name: persona-bench$/kubernetes.io\/metadata.name: persona-inference/' \
  "$test_dir/eval-policy.orig" >"$eval_policy"
assert_detected "평가 Pod egress를 운영 vLLM으로 변경" "DNS·DB·측정용 vLLM뿐이다"
cp "$test_dir/eval-policy.orig" "$eval_policy"

# ── 1차 비교 프로필의 엔진 인자 차이 ─────────────────────────────────────────
# 한 모델만 다른 인자를 쓰면 모델 차이와 설정 차이가 섞인다.
candidate=$(ls -d "$test_dir"/kustomize/components/serving-profiles/bench-* | grep -v 'bench-qwen3-4b-fp8$' | head -n 1)
[ -n "$candidate" ] || { echo "비교할 측정 프로필이 없다" >&2; exit 1; }
cp "$candidate/profile.yaml" "$test_dir/profile.orig"
sed 's/- FLASHINFER/- FLASH_ATTN/' "$test_dir/profile.orig" >"$candidate/profile.yaml"
assert_detected "측정 프로필 하나의 엔진 인자 변경" "엔진 인자가 서로 다르다"
cp "$test_dir/profile.orig" "$candidate/profile.yaml"

# ── 다운로드와 서빙의 revision 불일치 ────────────────────────────────────────
# 프로필을 거치지 않고 다운로드 Job의 revision만 덮어쓴 상황이다.
cat >>"$test_dir/kustomize/overlays/prod/persona-model-seed-qwen3-4b-fp8/kustomization.yaml" <<'YAML'
  - target:
      kind: Job
    patch: |-
      apiVersion: batch/v1
      kind: Job
      metadata:
        name: persona-vllm-model-seed
      spec:
        template:
          spec:
            containers:
              - name: seed
                env:
                  - name: MODEL_REVISION
                    value: "0000000000000000000000000000000000000000"
YAML
assert_detected "다운로드와 서빙의 revision 불일치" "다운로드 모델과 서빙 모델이 다르다"

# ── vLLM 시작 전 확인 ────────────────────────────────────────────────────────
# 렌더된 스크립트를 그대로 꺼내 합성 모델 폴더에 실행한다.
kubectl kustomize "$repo_dir/kustomize/overlays/prod/persona-vllm" | ruby -ryaml -e '
  pod = YAML.load_stream(STDIN.read).compact.find { |item| item["kind"] == "Deployment" }.dig("spec", "template", "spec")
  check = pod["initContainers"].find { |item| item["name"] == "verify-model-cache" }
  abort "시작 전 확인이 python3 -c 형태가 아니다" unless check["command"][0, 2] == ["python3", "-c"]
  print check["command"][2]
' >"$test_dir/check.py"

MODEL_ID=example/model
MODEL_REVISION=1111111111111111111111111111111111111111
MODEL_PATH="$test_dir/model"
export MODEL_ID MODEL_REVISION MODEL_PATH

prepare_model() {
  rm -rf "$MODEL_PATH"
  mkdir "$MODEL_PATH"
  printf 'weights' >"$MODEL_PATH/any-name.safetensors"
  printf '{"model_id": "%s", "revision": "%s"}' "$MODEL_ID" "$MODEL_REVISION" >"$MODEL_PATH/.persona-seed-complete.json"
  printf '{"model_id": "%s", "revision": "%s", "files": [{"path": "any-name.safetensors", "size": 7}]}' \
    "$MODEL_ID" "$MODEL_REVISION" >"$MODEL_PATH/.persona-seed-manifest.json"
}

# $1 사례 이름, $2 기대 문구
assert_blocked() {
  if python3 "$test_dir/check.py" >"$log" 2>&1; then
    echo "누락: $1 상태인데 시작을 허용했다" >&2
    exit 1
  fi
  grep -qF "$2" "$log" || { echo "기대와 다른 이유로 막았다: $1" >&2; cat "$log" >&2; exit 1; }
  echo "차단: $1"
}

prepare_model
python3 "$test_dir/check.py" >"$log" 2>&1 || { cat "$log" >&2; exit 1; }
echo "허용: 준비가 끝난 모델"

prepare_model
rm "$MODEL_PATH/.persona-seed-complete.json"
assert_blocked "완료 표시 없음" "not ready"

prepare_model
rm "$MODEL_PATH/any-name.safetensors"
assert_blocked "목록의 파일 없음" "not ready"

prepare_model
printf 'cut' >"$MODEL_PATH/any-name.safetensors"
assert_blocked "파일 크기 다름" "size mismatch"

prepare_model
sed 's/1111/2222/' "$MODEL_PATH/.persona-seed-complete.json" >"$test_dir/marker"
cp "$test_dir/marker" "$MODEL_PATH/.persona-seed-complete.json"
assert_blocked "완료 표시의 revision 다름" "mismatch"

echo "서빙 프로필 테스트 통과"
