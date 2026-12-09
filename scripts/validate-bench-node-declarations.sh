#!/bin/sh
# 측정용 GPU 노드 선언의 정적 검사. AWS와 클러스터에 접속하지 않고 파일만 읽는다.
#
# terraform test는 자신이 아는 자원의 값만 본다. 새 이름으로 선언한 ingress나 instance 속성은 보이지 않고,
# mock plan에서 값이 정해지지 않는 속성(instance profile, Spot)은 단정할 수 없다. 이 스크립트가 그 사각지대를 맡는다.
#
# root를 스크립트 위치 기준으로 구한다. scripts/test-bench-node-declarations.sh가 복사본을 검사할 때 쓴다.
set -eu

for tool in ruby grep sed; do
  command -v "$tool" >/dev/null 2>&1 || { echo "필요한 도구가 없습니다: $tool" >&2; exit 1; }
done

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
tf_dir="$root/terraform/envs/bench"
playbook="$root/ansible/gpu-node/playbooks/50-bench-auto-stop.yml"
failures=0

fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

[ -d "$tf_dir" ] || { echo "대상이 없습니다: $tf_dir" >&2; exit 1; }
[ -f "$playbook" ] || { echo "대상이 없습니다: $playbook" >&2; exit 1; }

# 주석을 지운 선언 본문. 이 저장소의 선언에는 "이 포트를 열지 않는다" 같은 설명 주석이 있어, 그대로 찾으면
# 설명을 위반으로 읽는다. tests/는 포트를 판정하는 쪽이라 제외한다.
declarations=$(for f in "$tf_dir"/*.tf; do sed 's/#.*$//' "$f"; done)

# API 6443, vLLM 8000, Cilium VXLAN 8472·health 4240, DCGM 9400, kubelet 10250, NodePort 30000-32767.
# 앞뒤가 숫자가 아닌 것만 잡는다. gp3 iops 3000처럼 비슷한 숫자를 오검출하지 않게 대역을 정확히 쓴다.
forbidden_ports='(^|[^0-9])(6443|8000|8472|4240|9400|10250|3[01][0-9][0-9][0-9]|32[0-6][0-9][0-9]|327[0-5][0-9]|3276[0-7])([^0-9]|$)'
if printf '%s\n' "$declarations" | grep -qE "$forbidden_ports"; then
  fail "선언에 금지된 클러스터 포트 숫자가 있다. 이 트래픽은 tailnet 안에서만 흐른다"
fi

# user_data는 IMDS와 state에 평문으로 남고, instance profile은 이 노드가 쓰지 않는 AWS 권한을 준다.
if printf '%s\n' "$declarations" | grep -qE '(^|[^a-z_])(user_data|user_data_base64|iam_instance_profile)[[:space:]]*='; then
  fail "user_data 또는 iam_instance_profile 선언이 있다"
fi

# Spot은 측정 도중 회수될 수 있다. 회수되면 그 회차 결과를 쓸 수 없다.
if printf '%s\n' "$declarations" | grep -qE '(instance_market_options|spot_)'; then
  fail "Spot 설정이 있다. 측정용 노드는 On-Demand다"
fi

if printf '%s\n' "$declarations" | grep -qE 'resource[[:space:]]+"aws_(eip|nat_gateway|lb|alb)"'; then
  fail "EIP·NAT Gateway·Load Balancer 선언이 있다. 중지 중에도 과금된다"
fi

ruby -ryaml - "$playbook" <<'RUBY' || failures=$((failures + 1))
# encoding: utf-8
Encoding.default_external = Encoding::UTF_8
plays = YAML.load_file(ARGV.fetch(0))
abort "FAIL: 자동 종료 playbook은 play 하나여야 한다" unless plays.is_a?(Array) && plays.length == 1
play = plays.first
# 운영 GPU 노드 inventory에는 이 그룹이 없다. gpu_nodes를 대상으로 하면 운영 노드도 꺼진다.
abort "FAIL: 자동 종료는 bench_gpu_nodes에만 적용한다(실제: #{play['hosts']})" unless play["hosts"] == "bench_gpu_nodes"
abort "FAIL: 자동 종료 기본값은 8시간이다" unless play.dig("vars", "bench_auto_stop_hours") == 8
text = File.read(ARGV.fetch(0))
abort "FAIL: 타이머가 부팅 시각 기준(OnBootSec)이 아니다. 재부팅 뒤 다시 예약되지 않는다" unless
  text.include?("OnBootSec={{ bench_auto_stop_hours }}h")
abort "FAIL: 타이머가 poweroff를 실행하지 않는다" unless text.include?("ExecStart=/usr/bin/systemctl poweroff")
RUBY

if [ "$failures" -ne 0 ]; then
  echo "측정용 노드 선언 검사 실패: ${failures}건" >&2
  exit 1
fi
echo "측정용 노드 선언 검사 통과 (공개 클러스터 포트 없음 / user_data·instance profile·Spot 없음 / 자동 종료 8시간)"
