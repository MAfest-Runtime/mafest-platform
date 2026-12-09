#!/bin/sh
# 원본 선언을 바꾸지 않고 복사본에 결함을 넣어 측정용 노드 검사가 실패하는지 확인한다.
# 각 사례는 (1) 검사가 실패하는지, (2) 기대한 이유로 실패하는지를 모두 본다.
# AWS에 접속하지 않고 자원을 만들지 않는다(terraform test는 mock_provider를 쓴다).
set -eu

for tool in terraform ruby mktemp cp rm mkdir sed grep; do
  command -v "$tool" >/dev/null 2>&1 || { echo "필요한 도구가 없습니다: $tool" >&2; exit 1; }
done

repo_dir=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/persona-bench-node.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM

mkdir -p "$test_dir/terraform/envs" "$test_dir/ansible/gpu-node" "$test_dir/scripts"
# `.terraform`까지 복사해 provider를 다시 받지 않는다.
cp -R "$repo_dir/terraform/envs/bench" "$test_dir/terraform/envs/"
cp -R "$repo_dir/ansible/gpu-node/playbooks" "$test_dir/ansible/gpu-node/"
cp "$repo_dir/scripts/validate-bench-node-declarations.sh" "$test_dir/scripts/"

tf_dir="$test_dir/terraform/envs/bench"
main_tf="$tf_dir/main.tf"
playbook="$test_dir/ansible/gpu-node/playbooks/50-bench-auto-stop.yml"
log="$test_dir/result.log"
backup="$test_dir/backup.orig"

if [ ! -d "$tf_dir/.terraform" ]; then
  echo "복사본에 provider가 없어 init을 실행한다 (네트워크가 필요하다)"
  (cd "$tf_dir" && terraform init -backend=false -input=false >/dev/null)
fi

run_validator() {
  sh "$test_dir/scripts/validate-bench-node-declarations.sh" >"$log" 2>&1
}

run_validator || { echo "기준 상태에서 정적 검사가 실패했다" >&2; cat "$log" >&2; exit 1; }
(cd "$tf_dir" && terraform test -no-color) >"$log" 2>&1 || { echo "기준 상태에서 terraform test가 실패했다" >&2; cat "$log" >&2; exit 1; }
echo "기준: 정적 검사와 terraform test 통과"

# $1 사례 이름, $2 기대 문구
assert_detected() {
  if run_validator; then
    echo "누락: $1 — 검사가 결함을 놓쳤다" >&2
    exit 1
  fi
  grep -qF "$2" "$log" || { echo "기대와 다른 이유로 실패했다: $1" >&2; cat "$log" >&2; exit 1; }
  echo "검출: $1"
}

# $1 사례 이름, $2 기대 문구, 표준 입력: main.tf 끝에 붙일 선언
assert_tf_injection_detected() {
  cp "$main_tf" "$backup"
  cat >>"$main_tf"
  assert_detected "$1" "$2"
  cp "$backup" "$main_tf"
}

# terraform test가 모르는 새 이름의 ingress다.
assert_tf_injection_detected "새 이름의 공개 vLLM 8000 ingress" "금지된 클러스터 포트" <<'TF'
resource "aws_vpc_security_group_ingress_rule" "injected_vllm" {
  security_group_id = aws_security_group.bench.id
  ip_protocol       = "tcp"
  from_port         = 8000
  to_port           = 8000
  cidr_ipv4         = "0.0.0.0/0"
}
TF

assert_tf_injection_detected "user_data 선언" "user_data 또는 iam_instance_profile" <<'TF'
resource "aws_instance" "injected_with_user_data" {
  ami           = data.aws_ami.ubuntu.id
  instance_type = "g6.xlarge"
  user_data     = "placeholder"
}
TF

cp "$main_tf" "$backup"
sed 's/^  instance_initiated_shutdown_behavior = "stop"$/&\n  instance_market_options {\n    market_type = "spot"\n  }/' "$backup" >"$main_tf"
grep -q 'market_type = "spot"' "$main_tf" || { echo "Spot 사례를 만들지 못했다" >&2; exit 1; }
assert_detected "Spot 설정" "Spot 설정이 있다"
cp "$backup" "$main_tf"

# 운영 GPU 노드까지 꺼지는 경로다.
cp "$playbook" "$backup"
sed 's/^  hosts: bench_gpu_nodes$/  hosts: gpu_nodes/' "$backup" >"$playbook"
assert_detected "자동 종료 대상을 gpu_nodes로 변경" "bench_gpu_nodes에만"
cp "$backup" "$playbook"

echo "측정용 노드 선언 테스트 통과"
