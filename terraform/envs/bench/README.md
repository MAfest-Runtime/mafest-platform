# bench — 모델 비교용 GPU worker (`persona-gpu-bench-01`)

상태: **선언 초안.** `terraform plan`·`apply`를 실행한 적이 없고 EC2를 만든 적도 없다. 이 디렉터리에 파일이
있다는 것을 "노드가 존재한다"로 읽지 않는다.

## 목적

운영 GPU(`persona-gpu-01`)는 한 장뿐이라 다른 모델을 띄우려면 운영 추론을 멈춰야 한다. 비교할 때만 이 노드를
켜서 모델을 바꿔 가며 재고, 회차가 끝나면 디스크까지 지운다. 상시 두 대 운영이 아니다.

`terraform/envs/prod`와 `terraform/envs/mem-lab`을 **건드리지 않는다.** state가 따로라서 이 노드를 지우는 명령이
운영 GPU에 닿지 않는다. 공유 모듈도 만들지 않는다. 한쪽을 고칠 때 다른 쪽 기준선이 함께 바뀌는 결합이 생기기 때문이다.

## 다른 두 환경과 비교

| 항목 | envs/prod (운영 GPU) | mem-lab | bench |
| --- | --- | --- | --- |
| 인스턴스 | `g6.xlarge` | `t3a.medium` | `g6.xlarge` (운영과 같게 고정) |
| 루트 볼륨 | gp3 100 GiB | gp3 30 GiB | gp3 100 GiB, 인스턴스와 함께 삭제 |
| 공인 주소 | EIP | 자동 할당 | 자동 할당. 중지 중 EIP 요금이 없고 stop/start 뒤 주소가 바뀐다 |
| `prevent_destroy` | 있음 | 없음 | 없음. 회차가 끝나면 지우는 것이 정상 수명주기다 |
| 게스트 종료 | stop | stop | stop. 자동 종료 타이머가 이 동작에 기댄다 |
| 자동 종료 | 없음 | 없음 | 부팅 후 8시간(바꿀 수 있음) |
| `reserved_cidrs` | 없음 | 필수 + 겹침 계산 | 필수 + 겹침 계산 |

같은 것: IMDSv2 required·hop limit 1·metadata tags disabled, instance profile 없음, `user_data` 없음,
public inbound 기본 차단, 암호화 gp3, outbound 전체 허용(송신 필터링은 하지 않는다).

회차 전체의 순서는 [측정 회차 절차](../../../bootstrap/persona-bench/MEASUREMENT.md)에 있다.

## 생성 전에 반드시 확인

1. 현재 AWS 신원과 서울 리전을 직접 확인하고 `expected_account_id`를 설정한다.
2. 서울 `Running On-Demand G and VT instances` 할당량이 **운영 GPU와 합쳐 8 vCPU 이상**인지 확인한다.
   g6.xlarge는 4 vCPU다. 부족하면 별도 승인을 받아 증설을 신청한다. 할당량은 재고를 보장하지 않는다.
3. 선택한 AZ에 g6.xlarge offering이 있는지 확인한다.
4. Canonical Ubuntu 24.04 amd64 서버 AMI ID를 고정한다. 운영 GPU 노드와 같은 driver 절차를 쓰기 때문이다.
5. `reserved_cidrs`를 실제 클러스터와 다른 VPC에서 읽는다(`terraform.tfvars.example`에 읽는 곳을 적었다).
6. 비용을 공식 콘솔에서 다시 확인한다. 2026-12 기준 서울 g6.xlarge On-Demand는 시간당 약 0.99달러다.
   자동 종료 기본값 8시간이면 인스턴스 요금이 약 8달러다. gp3 100 GiB, 공인 IPv4, 전송 요금은 별도이고,
   gp3는 중지 중에도 과금된다. 월 10~20만원 예산 안에서 회차 시간을 정한다.
7. 초기 SSH용 공개 키와 관리자 공인 `/32`를 준비한다.
8. 이 검토와 생성 허가 뒤에만 `launch_review_confirmed=true`로 plan을 실행한다. 이 값은 수동 확인 표시이며
   할당량이나 가격을 자동으로 검사하지 않는다.

실제 apply는 별도 승인 뒤 검토한 saved plan으로만 한다. 이 README나 로컬 검사 통과는 실행 허가가 아니다.

## CIDR 겹침 게이트

mem-lab과 같은 계산이다. 각 CIDR을 `[시작, 시작+크기)` 정수 구간으로 바꿔 비교하고, `aws_vpc.lab`의
`precondition`이 plan을 멈춘다. 입력한 목록과의 비교이므로, 목록에서 빠진 경로와의 충돌은 잡지 못한다.

## host 준비와 자동 종료

운영 GPU 노드와 같은 `ansible/gpu-node` playbook을 쓴다. inventory는 `inventory.bench.example.yml`을 복사해
실제 값으로 채운다(Git에 넣지 않는다).

```text
00-preflight → 10-base → 20-tailscale → [사람: tailscale up]
→ 25-tailscale-podcidr-guard → 30-gpu-runtime → 50-bench-auto-stop → 40-join-preflight → [사람: kubeadm join]
```

- driver·toolkit·kube 패키지 버전은 운영 GPU 노드와 같은 값을 넘긴다.
- `50-bench-auto-stop`은 `bench_gpu_nodes` 그룹에만 적용된다. 부팅 후 8시간에 OS를 끄고, 인스턴스는 **중지**된다.
  시간은 `-e bench_auto_stop_hours=<1~24>`로 바꾼다. 이미 지난 시간으로 줄이면 바로 꺼지므로 playbook이 거부한다.
- 자동 종료는 GPU 시간 요금만 멈춘다. 디스크 요금은 `terraform destroy`까지 계속 나간다.
- 조인할 때 label과 taint를 등록하는 방법은 [측정용 vLLM 적용 절차](../../../bootstrap/persona-bench/README.md)에 있다.

## 종료 절차

순서를 지킨다. 각 단계는 다음 단계가 무엇을 지우는지에 기대고 있다.

| # | 단계 | 건너뛰면 |
| --- | --- | --- |
| 1 | 측정 결과 회수 | destroy 때 노드 디스크와 함께 사라진다 |
| 2 | `kubectl cordon persona-gpu-bench-01` | 정리 도중 새 Pod가 들어온다 |
| 3 | 측정 Pod가 없음을 확인 | 무엇이 측정 중이었는지 모른 채 노드와 함께 사라진다 |
| 4 | `kubectl delete node persona-gpu-bench-01` | API에 죽은 노드가 남아 스케줄링 판단이 흐려진다 |
| 5 | host에서 `kubeadm reset` | 같은 host를 다시 쓰면 오래된 상태로 조인한다 |
| 6 | tailnet 관리 화면에서 device 제거 | 다음 노드가 같은 주소를 받으면 경로가 엉킨다 |
| 7 | `terraform destroy` | 디스크 요금이 계속 나간다. 중지 상태로 두면 인스턴스 요금만 멈춘다 |

```sh
# 3번 확인: kube-system·monitoring의 DaemonSet Pod만 남아 있어야 한다.
kubectl get pods -A -o wide --field-selector spec.nodeName=persona-gpu-bench-01
```

`persona-bench` namespace의 PVC와 PV 정리는 측정 절차 문서에서 다룬다. 7번에서 노드 디스크가 지워지므로 PV의
실제 파일도 함께 사라지지만, API의 PV 객체는 남는다(Retain).

## 검증

```sh
terraform init -backend=false
terraform fmt -check -recursive
terraform validate
terraform test
# 저장소 루트에서
sh scripts/validate-bench-node-declarations.sh
sh scripts/test-bench-node-declarations.sh
```

`terraform test`는 `mock_provider`를 쓰므로 AWS에 접속하지 않고 자원을 만들지 않는다.

### 검증하지 않은 것

- 실제 AWS 동작 전부. 할당량, AZ 재고, AMI, 가격은 plan 시점에 실제 계정에서 확인한다.
- Ansible. 개발 환경에 `ansible`이 없어 `--syntax-check`와 `ansible-lint`를 돌리지 못했다. YAML 파싱만 확인했다.
- 자동 종료 타이머가 실제로 인스턴스를 중지하는지. 첫 회차에서 짧은 값으로 확인한다.
- tailnet 경로, 조인, GPU 인식.
