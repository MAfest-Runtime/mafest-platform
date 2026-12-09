# 모델 비교 측정 회차 절차

측정용 GPU 노드를 켜서 모델을 비교하고, 결과를 회수한 뒤 모두 지울 때까지의 순서다. 세부 명령은 두 문서에 있고,
이 문서는 순서와 판정 기준을 정한다.

- [측정용 노드 Terraform 안내](../../terraform/envs/bench/README.md): 생성 전 확인, host 준비, 자동 종료, 노드 종료
- [측정용 vLLM 적용 절차](README.md): 클러스터 준비, 조인, 다운로드, 기동, 품질·속도 측정

**이 문서는 실행 허가가 아니다.** 노드 생성(과금), 클러스터 적용, 삭제는 각 단계에서 사용자 승인을 받는다.
문서와 로컬 검사가 있다는 것은 노드가 있거나 측정을 했다는 뜻이 아니다.

## 한눈에 보기

| 단계 | 하는 일 | 다음으로 넘어가는 조건 |
| --- | --- | --- |
| 0 | 시작 전 확인과 승인 | 아래 체크리스트 전부 확인, 사용자 승인 |
| 1 | 노드 생성, host 준비, 조인 | 준비 판정표 전부 통과 |
| 2 | 1차: 품질로 거르기 | 다섯 모델의 정답표 결과 기록 |
| 3 | 2차: 속도 비교 | 남은 모델의 재전송 결과 기록 |
| 4 | 결과 회수 | 결과 양식 작성, 원자료를 로컬로 가져옴 |
| 5 | 정리 | 측정 자원, 노드, AWS 자원 삭제 |

## 0) 시작 전 확인

| # | 확인 | 어디서 |
| --- | --- | --- |
| 1 | AWS 계정과 서울 리전 | `aws sts get-caller-identity`, `terraform.tfvars`의 `expected_account_id` |
| 2 | G/VT 할당량이 운영 GPU와 합쳐 8 vCPU 이상 | Service Quotas 콘솔 |
| 3 | 선택한 AZ의 g6.xlarge offering | EC2 콘솔 또는 `describe-instance-type-offerings` |
| 4 | Ubuntu 24.04 amd64 AMI ID | Canonical 공식 목록 |
| 5 | `reserved_cidrs`를 실제 클러스터에서 읽음 | `terraform.tfvars.example`의 주석 |
| 6 | 현재 가격과 예상 사용 시간 | 공식 가격표. 아래 "시간 예산" |
| 7 | 이번 회차에 쓸 정답표와 녹화 요청이 준비됨 | 아래 "mafest 쪽 확인" |
| 8 | **사용자 승인**(노드 생성과 예상 비용) | 승인 시각과 범위를 결과 양식에 적는다 |

**시간 예산.** 1차는 모델 5개 × 3회, 2차는 남은 모델 × 동시성 4단계 × 3회다. 모델 전환마다 기동이 수 분 걸린다.
자동 종료 기본값(8시간)을 넘길 것 같으면 1차와 2차를 다른 날로 나눈다. 1차가 끝난 날에는 노드를 중지(stop)만 하고,
다음 날 다시 켜면 받아 둔 모델이 남아 있다. 중지 중에도 디스크 요금은 나간다.

**mafest 쪽 확인.** 평가와 재전송은 mafest 코드를 쓴다.

| 항목 | 현재 확인 내용 | 첫 회차 전에 할 일 |
| --- | --- | --- |
| 평가 도구가 별도 Pod에서 동작하는가 | 운영 이미지(mafest `273e37d`)에 `mafest.tools.llm_eval`이 들어 있다. 평가 Pod는 운영 API와 같은 이미지·환경을 쓴다 | 첫 회차에서 1문항으로 먼저 실행해 확인한다 |
| 평가가 남기는 세션 기록 | 실행 키마다 행이 생기고 보존 기한(`retain_until`)이 기록되지만, 기한이 지난 행을 지우는 코드는 없다 | 그대로 둘지, mafest에 정리 기능을 넣을지 정한다. 평가 행만 골라 지울 표지는 없다 |
| 정답표 전달 | 기본 경로는 mafest 저장소의 `tests/fixtures/eval_gold.json`이고 앱 이미지에는 없다 | 로컬 파일을 평가 Pod `/tmp`로만 복사한다 |
| 녹화 요청 재전송 | ops-lab `experiments/LLM-02-baseline/replay.py`(표준 라이브러리 + httpx). 녹화된 `body.model`을 그대로 보낸다 | 측정 프로필 이름으로 바꾼 사본을 보낸다(아래 3단계) |

## 1) 준비

[Terraform 안내](../../terraform/envs/bench/README.md)의 생성 절차와 host 준비, [적용 절차](README.md)의 0)~1)을 따른다.
클러스터를 바꾸기 전에는 매번 context, API 대상, namespace를 읽기 전용으로 확인한다.

```bash
kubectl config current-context
kubectl --context $CTX cluster-info
kubectl --context $CTX get ns persona-bench mafest-app mafest-data
```

**준비 판정표.** 하나라도 실패하면 측정을 시작하지 않는다. 원인을 고치거나 회차를 접고 5단계로 간다.

| 확인 | 기대 |
| --- | --- |
| 노드 | `persona-gpu-bench-01` Ready, 측정 역할 label과 `gpu-bench` taint |
| GPU | 할당 가능한 `nvidia.com/gpu` 1장, device plugin·DCGM exporter Running |
| 격리 | 이 노드에 DaemonSet Pod만 있다. 운영 vLLM은 그대로 `persona-gpu-01`에 있다 |
| 지표 | Prometheus Targets에서 측정용 노드의 node-exporter·DCGM이 UP |
| 경로 | 측정용 vLLM 기동 후 부하 생성 Pod에서 `/v1/models` 응답 |
| 자동 종료 | host에서 `systemctl list-timers persona-bench-auto-stop.timer`에 다음 실행 시각이 보인다 |

## 2) 1차: 품질로 거르기

모든 모델이 같은 엔진 인자(n-gram 끔)를 쓴다. 모델 차이만 보려는 것이다.

1. 기준 모델(`qwen3-4b-fp8`)을 받아 띄우고 정답표를 **3회** 실행한다. 세 번의 범위를 원래 흔들림으로 본다.
2. 후보마다 같은 순서로 받고, 띄우고, 정답표를 3회 실행한다.
   - 기동하지 못하면 이유(메모리 부족, attention 백엔드 미지원 등)를 기록하고, 프로필을 바꿀지 제외할지 정한다.
     프로필을 바꾸면 그 사실도 결과에 남긴다.
   - 첫 실행에서 구조화 출력(JSON) 오류가 계속 나면 바로 제외한다.
3. **탈락 기준**: 후보의 정답 문항 수 중앙값이 기준 모델의 최저치보다 낮거나, 오류 수가 기준 모델의 최대치보다 많으면 제외한다.

탈락은 "지금 프롬프트로 바로 바꿀 수 없다"는 뜻이다. 프롬프트가 현재 Qwen에 맞춰져 있어 다른 모델이 불리할 수 있다.

## 3) 2차: 속도 비교

남은 후보와 기준 모델을 각자 n-gram을 켠 설정으로 잰다.

1. **2차 프로필 추가**: 남은 모델마다 1차 프로필을 복사해 `bench-<모델>-ngram`을 만든다. 엔진 인자 끝에 운영과 같은
   `--speculative-config` 한 쌍만 더하고, 노출 이름은 `bench/<모델>-ngram`으로 바꾼다. overlay는 `serving-<모델>-ngram`만 만든다
   (다운로드는 1차의 `seed-<모델>`을 그대로 쓴다). `sh scripts/validate-serving-profiles.sh`가 이 규칙을 검사한다.
   이 변경은 회차 전에 PR로 올린다.
2. **녹화 요청 준비**: 1차의 기준 모델 평가 결과에서 `requests.jsonl`을 쓴다. 부하 생성 Pod의 `/tmp`로 복사하고,
   모델 이름만 바꾼 사본을 만든다.

   ```bash
   kubectl --context $CTX -n persona-bench cp ./eval-qwen3-4b-fp8-1/requests.jsonl ${LOAD#pod/}:/tmp/requests.jsonl
   kubectl --context $CTX -n persona-bench exec $LOAD -- python3 -c '
   import json, sys
   model = sys.argv[1]
   target = "/tmp/requests-" + model.rsplit("/", 1)[-1] + ".jsonl"
   with open("/tmp/requests.jsonl") as src, open(target, "w") as dst:
       for line in src:
           row = json.loads(line)
           if isinstance(row.get("body"), dict):
               row["body"]["model"] = model
           dst.write(json.dumps(row, ensure_ascii=False) + "\n")
   ' bench/<모델>-ngram
   ```

3. **재전송**: 프로필마다 같은 요청을 동시 1·2·4·8로 **세 번씩** 보낸다. `replay.py`를 부하 생성 Pod `/tmp`에 복사해 실행한다.
4. **매 실행 전 같은 상태로 맞춘다.**
   - **준비 요청**: 재전송기의 `--warmup`(기본 5건)이 먼저 보내고 결과에서 뺀다.
   - **prefix cache**: vLLM은 앞선 요청의 prefix를 재사용한다. 반복 사이에 상태가 달라지면 뒤 실행이 유리해진다.
     프로필마다 첫 반복 전에 vLLM을 다시 띄우고(같은 overlay를 delete 후 apply), 반복 순서를 결과에 적는다.
   - **CPU 포화**: 실행하는 동안 측정용 노드의 CPU 사용률을 기록한다. 4 vCPU를 거의 다 쓰면 그 결과는 GPU나 모델이 아니라
     CPU에 막힌 것이므로 표에 표시한다.

## 4) 결과 회수

[결과 양식](RESULT-TEMPLATE.md)을 로컬에 복사해 채운다. 원자료(`quality.jsonl`, `requests.jsonl`, 재전송 결과)는 로컬로 가져온다.
**채운 결과와 원자료에는 정답표 질문이 들어 있으므로 Git, 공개 보고서, 로그에 올리지 않는다.** 공유할 때는 집계 숫자만 쓴다.

## 5) 정리

순서를 지킨다. **삭제 단계마다 정확한 대상(context, namespace, 이름)을 출력해 확인하고 사용자 승인을 받은 뒤 실행한다.**

| # | 단계 | 명령 또는 위치 |
| --- | --- | --- |
| 1 | 결과 회수 확인 | 4단계 |
| 2 | 평가·부하 Pod와 추가 정책 제거 | `kubectl delete -k kustomize/overlays/bench/quality-eval`, `.../load-generator` |
| 3 | 측정용 vLLM 제거 | `kubectl delete -k kustomize/overlays/bench/serving-<모델>` |
| 4 | 노드 cordon, 남은 Pod 확인 | [Terraform 안내](../../terraform/envs/bench/README.md) 종료 절차 2~3번 |
| 5 | 클러스터에서 노드 제거 | 같은 절차 4번 |
| 6 | host에서 `kubeadm reset` | 같은 절차 5번 |
| 7 | tailnet에서 device 제거 | 같은 절차 6번 |
| 8 | 측정 환경 namespace 제거 | `kubectl delete -k kustomize/overlays/bench/environment` |
| 9 | 남은 PV 객체 제거 | 아래 "볼륨 정리" |
| 10 | AWS 자원 삭제 | `terraform destroy`(같은 절차 7번) |

**볼륨 정리.** 측정용 모델 볼륨은 local-path(Retain)다.

- PVC는 8번에서 namespace와 함께 지워진다.
- PV 객체는 Retain이라 `Released`로 남는다. `kubectl get pv | grep persona-bench`로 이름을 확인하고 승인 후 지운다.
- 노드 디스크의 파일은 PV를 지워도 남지만, 10번에서 인스턴스와 함께 디스크가 지워진다(`delete_on_termination`).
- 노드를 지우지 않고 다음 회차까지 둘 때는 PVC와 PV를 그대로 둔다. 받아 둔 모델을 다시 쓴다.

**운영 쪽에 남는 것.** 운영 정책, 운영 vLLM, 운영 대시보드는 이 절차에서 바뀌지 않는다. 평가가 남긴 세션 기록은 0단계에서
정한 방식대로 둔다.

## 중단됐을 때

| 상황 | 상태 | 이어서 하기 | 접기 |
| --- | --- | --- | --- |
| 자동 종료로 꺼짐 | 인스턴스 중지, 디스크와 모델 유지, 노드 NotReady | 인스턴스 시작 → 노드 Ready 확인 → 준비 판정표 다시 확인 → 끊긴 모델의 반복을 처음부터 다시 | 인스턴스 시작 후 5단계 전체, 또는 시작 없이 `terraform destroy`(클러스터의 노드 객체와 tailnet device는 따로 지운다) |
| 측정 중 vLLM 재시작 | 그 반복의 결과가 섞임 | 그 반복을 버리고 다시 실행 | — |
| 노드 생성 실패(재고 없음 등) | 일부 AWS 자원만 생김 | 다른 AZ로 다시 검토 | `terraform destroy` |

끊긴 반복의 결과는 버리고 결과 양식에 이유를 적는다. 일부만 끝난 결과를 완료된 반복으로 세지 않는다.

## 검사와 실제를 구분한다

| 종류 | 무엇을 보장하는가 |
| --- | --- |
| 로컬 검사(`validate-*`, `test-*`, `terraform test`) | 선언이 규칙을 지킨다. 클러스터나 AWS와 무관하다 |
| 실제 적용 | 자원이 만들어졌다. 측정이 맞다는 뜻은 아니다 |
| 실제 측정 | 결과 양식에 적힌 조건에서 잰 값이다. 다른 조건으로 일반화하지 않는다 |
