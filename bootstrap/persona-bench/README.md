# 측정용 vLLM 적용 절차

운영 추론을 멈추지 않고 측정용 GPU 노드에서 모델을 하나씩 띄우는 절차다. **선언만 있고 적용한 적이 없다.**
회차 전체의 순서와 판정 기준은 [측정 회차 절차](MEASUREMENT.md)를 먼저 읽는다.
적용은 사람이 하며, 측정용 노드 생성과 클러스터 변경은 각각 승인이 필요하다.

## 전제

| 항목 | 값 |
| --- | --- |
| 노드 | `persona-gpu-bench-01`, Ready |
| label | `personaruntime.xyz/node-pool=gpu`, `personaruntime.xyz/gpu-role=bench` |
| taint | `personaruntime.xyz/dedicated=gpu-bench:NoSchedule` |
| GPU | `nvidia.com/gpu` 1장이 할당 가능 |
| 볼륨 | local-path가 이 노드에 볼륨을 만들 수 있음 |

하나라도 빠지면 Pod가 Pending에 머문다. 노드 생성, host 준비, 자동 종료, 노드 삭제는
[측정용 노드 Terraform 안내](../../terraform/envs/bench/README.md)를 따른다.

## 0) 측정용 노드를 받기 전에 반영할 선언

측정용 노드에서도 GPU 등록, 지표 수집, 볼륨 생성이 되도록 아래 선언이 이미 Git에 있다. 노드를 조인하기 전에 반영한다.

| 선언 | 반영 방법 | 운영 GPU 노드 영향 |
| --- | --- | --- |
| NVIDIA device plugin | Argo `nvidia-device-plugin` 수동 Sync | DaemonSet Pod 재시작 |
| DCGM exporter | Argo `dcgm-exporter` 수동 Sync | exporter 재시작, 그동안 GPU 지표 공백 |
| node-exporter | Argo `monitoring-stack` 수동 Sync | node-exporter 재시작, 그동안 노드 지표 공백 |
| local-path 허용 노드 | `bootstrap/local-path` 수동 적용 | 없음 |

- Sync 전에 `scripts/argo-preflight.sh`로 승인 SHA와 diff를 확인한다.
- DaemonSet 변경은 운영 GPU 노드의 Pod도 다시 시작한다. **측정용 노드에서 vLLM을 띄운 동안에는 적용하지 않는다.**
  측정 결과의 GPU 지표가 끊기기 때문이다.
- RuntimeClass `nvidia`는 바꾸지 않는다. 운영 taint만 허용하므로 운영 vLLM은 측정용 노드로 가지 않는다.

## 0-1) 조인할 때 label과 taint 등록

label과 taint는 `kubeadm join`의 설정 파일로 **처음부터** 등록한다. 조인한 뒤 `kubectl taint`로 붙이면 그 사이에
일반 Pod가 GPU 노드로 들어올 수 있다.

설정 파일은 host에만 만들고 Git, 채팅, 로그에 남기지 않는다. join token과 CA hash가 들어가기 때문이다. 아래는 형태만
보여 주는 예시이며 `<...>` 값은 실제 클러스터에서 새로 받는다. API server가 v1.36이므로 `kubeadm.k8s.io/v1beta4`를 쓴다.

```yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: JoinConfiguration
discovery:
  bootstrapToken:
    apiServerEndpoint: <control-plane 주소>:6443
    token: <join token>
    caCertHashes:
      - <sha256:CA hash>
nodeRegistration:
  name: persona-gpu-bench-01
  kubeletExtraArgs:
    - name: node-labels
      value: personaruntime.xyz/node-pool=gpu,personaruntime.xyz/gpu-role=bench
  taints:
    - key: personaruntime.xyz/dedicated
      value: gpu-bench
      effect: NoSchedule
```

```bash
# GPU host에서. 파일 권한을 먼저 좁히고, 조인이 끝나면 지운다.
sudo install -m 600 /dev/null /root/bench-join.yaml
sudoedit /root/bench-join.yaml
sudo kubeadm join --config /root/bench-join.yaml
sudo rm /root/bench-join.yaml
```

조인 뒤 확인:

```bash
kubectl --context $CTX get node $NODE -L personaruntime.xyz/node-pool,personaruntime.xyz/gpu-role
kubectl --context $CTX get node $NODE -o jsonpath='{.spec.taints}{"\n"}'
kubectl --context $CTX get pods -A -o wide --field-selector spec.nodeName=$NODE
```

- cilium, kube-proxy, device plugin, DCGM exporter, node-exporter만 떠 있어야 한다. 그 밖의 Pod가 보이면 멈추고 원인을 찾는다.
- `nvidia.com/gpu`가 할당 가능 자원에 1로 보여야 한다.
- `taint`를 제거해서 문제를 해결하지 않는다. 운영 Pod가 측정용 노드로 들어오게 된다.

```bash
CTX=<홈 클러스터 context>
NODE=persona-gpu-bench-01
kubectl config get-contexts
kubectl --context $CTX cluster-info
kubectl --context $CTX get node $NODE -L personaruntime.xyz/node-pool,personaruntime.xyz/gpu-role
kubectl --context $CTX get node $NODE -o jsonpath='{.spec.taints}{"\n"}{.status.allocatable}{"\n"}'
sh scripts/validate-serving-profiles.sh
```

## 1차 비교 모델

모든 프로필이 같은 엔진 인자(문맥 16,384토큰, FLASHINFER, n-gram 끔, `--generation-config vllm`)를 쓴다.
아래 `MODEL` 값으로 seed와 serving overlay를 고른다. revision과 접근 조건은 2026-12-09 Hugging Face API로 확인했다.

| `MODEL` | 모델 | 파일 합계 | 노출 이름 | 참고 |
| --- | --- | ---: | --- | --- |
| `qwen3-4b-fp8` | Qwen3-4B-Instruct-2507 FP8 | 4.8GiB | `bench/qwen3-4b-fp8` | 비교 기준, 운영과 같은 체크포인트 |
| `qwen35-4b` | Qwen3.5-4B | 8.7GiB | `bench/qwen35-4b` | `generation_config.json` 없음, 이미지 입력 구조 |
| `gemma4-12b-qat` | Gemma 4 12B QAT W4A16 | 9.6GiB | `bench/gemma4-12b-qat` | 4bit, 이미지 입력 구조 |
| `kanana2-3b` | Kanana 2 3B Instruct | 6.5GiB | `bench/kanana2-3b` | 전용 라이선스("Powered by Kanana" 표시, 일부 상업 이용 별도 계약) |
| `midm2-mini` | Midm 2.0 Mini Instruct | 4.3GiB | `bench/midm2-mini` | MIT |

- 다섯 모델 모두 고정한 vLLM 0.29.0이 지원하는 구조이고 `--trust-remote-code`가 필요 없다. 실제 기동은 확인하지 않았다.
- 정밀도는 각 저장소의 가중치를 따른다(FP8, BF16, 4bit). 결과에 함께 적는다.
- 한 모델이 이 조건으로 기동하지 못하면(메모리 부족, attention 백엔드 미지원) 그 프로필만 바꾸고, 바꾼 이유를
  결과에 남긴다. `scripts/validate-serving-profiles.sh`의 같은 인자 검사도 함께 고친다.

**용량.** 다섯 모델 합계는 약 34GiB이고 컴파일 cache가 조금 더해진다. 모델 볼륨 요청은 60Gi다. 노드 디스크
100GiB에는 OS와 vLLM 이미지(압축본과 풀린 본을 함께 저장)도 들어간다. kubelet은 디스크 사용률이 기본 85%를 넘으면
이미지를 지우기 시작하므로, 각 seed 전에 아래로 남은 공간을 본다.

```bash
kubectl --context $CTX -n persona-bench exec deploy/persona-vllm -c vllm -- df -h /models
```

vLLM이 떠 있지 않으면 `df`를 볼 Pod가 없다. 그때는 GPU host에서 `df -h /opt/local-path-provisioner`로 본다.

## 1) 환경 준비

```bash
kubectl --context $CTX apply -k kustomize/overlays/bench/environment
kubectl --context $CTX -n persona-bench get pvc,networkpolicy,ciliumnetworkpolicy
```

PVC는 첫 다운로드 Job이 배치될 때까지 Pending이 정상이다.

## 2) 모델 다운로드

```bash
MODEL=qwen3-4b-fp8
kubectl --context $CTX apply -k kustomize/overlays/bench/seed-$MODEL
kubectl --context $CTX -n persona-bench logs -f job/persona-vllm-model-seed-$MODEL
kubectl --context $CTX -n persona-bench get job persona-vllm-model-seed-$MODEL
```

Job이 `Complete`가 된 뒤에만 다음 단계로 간다. 실패한 Job은 자동으로 다시 시도하지 않는다.

외부 호스트는 운영에서 확인한 세 곳만 열려 있다. 다른 모델 저장소가 다른 CDN 호스트를 쓸 수 있다. 다른 호스트 때문에 막히면 추측해서 열지 않고
[기존 관측 절차](../persona-model-seed/README.md)의 2)~6)을 따른다. 그 문서의 명령에서 다음을 바꾼다.

- namespace `persona-inference` → `persona-bench`, 노드 `persona-gpu-01` → `persona-gpu-bench-01`
- Job과 overlay → 위 2)의 이름
- 관측 정책은 파일에 운영 namespace가 적혀 있으므로 아래처럼 바꿔 적용한다.

```bash
sed 's/namespace: persona-inference$/namespace: persona-bench/' \
  kustomize/base/networkpolicy/persona-inference/allow-model-seed-observe.yaml \
  | kubectl --context $CTX apply -f -
```

HTTPS 대상에는 확인한 이름만 `matchName`으로 더하고 와일드카드를 쓰지 않는다. 확인이 끝나면 관측 정책을 지운다.
상시 정책의 호스트 목록은 운영과 측정이 함께 쓰므로, 호스트를 더하면 운영 선언도 바뀐다.

## 3) vLLM 기동

```bash
kubectl --context $CTX apply -k kustomize/overlays/bench/serving-$MODEL
kubectl --context $CTX -n persona-bench rollout status deploy/persona-vllm --timeout=15m
kubectl --context $CTX -n persona-bench get pod -o wide
```

- Pod가 `persona-gpu-bench-01`에 있어야 한다. 다른 노드에 있으면 멈추고 배치를 확인한다.
- 모든 측정 프로필이 Deployment `persona-vllm`을 함께 쓴다. 다른 프로필을 적용하면 앞 모델이 먼저 내려간다.
- 이 vLLM을 부를 수 있는 것은 부하 생성 Pod, 품질 평가 Pod(올렸을 때만), Prometheus뿐이다. 기동은 Pod 안에서 먼저 확인한다.

```bash
kubectl --context $CTX -n persona-bench exec deploy/persona-vllm -c vllm -- python3 -c \
  'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/v1/models").read().decode())'
```

응답의 모델 이름이 `bench/qwen3-4b-fp8`이면 이 프로필이 떠 있는 것이다.

## 3-0) 품질 측정(정답표)

평가 Pod는 운영 API와 같은 이미지·환경 변수·Secret 참조로 앱을 프로세스 안에서 띄우고(`mafest.tools.llm_eval`),
LLM만 측정용 vLLM으로 보낸다. 홈 워커(`k8s-worker1`, `k8s-worker2`)의 `mafest-app` namespace에서 뜨며 운영 API Service의
대상이 아니다. 평가 Pod와 그 Pod가 쓰는 정책 세 개(mafest-app egress, DB ingress, 측정용 vLLM ingress)를 한 번에 올리고 지운다.

```bash
kubectl --context $CTX apply -k kustomize/overlays/bench/quality-eval
kubectl --context $CTX -n mafest-app wait --for=condition=Ready pod -l app.kubernetes.io/name=mafest-eval --timeout=10m
EVAL=$(kubectl --context $CTX -n mafest-app get pod -l app.kubernetes.io/name=mafest-eval -o name)
```

정답표는 이미지와 Git에 없다. mafest 담당이 준 파일을 Pod의 `/tmp`에만 복사한다(평가 Pod `/tmp`는 크기 제한 emptyDir).

```bash
kubectl --context $CTX -n mafest-app cp <정답표 파일> ${EVAL#pod/}:/tmp/eval_gold.json
MODEL=qwen3-4b-fp8
RUN=$MODEL-1
kubectl --context $CTX -n mafest-app exec $EVAL -- env MAFEST_LLM_MODEL=bench/$MODEL \
  python -m mafest.tools.llm_eval --out /tmp/$RUN --gold /tmp/eval_gold.json --run-id $RUN \
  --vllm-image <측정용 vLLM 이미지 digest> --model-path <프로필의 모델 경로>
kubectl --context $CTX -n mafest-app cp ${EVAL#pod/}:/tmp/$RUN ./eval-$RUN
```

- 다른 모델을 잴 때는 측정용 vLLM을 그 프로필로 바꾸고 `MODEL`만 바꿔 다시 실행한다. 평가 Pod는 다시 띄우지 않아도 된다.
- 기준 모델과 후보마다 세 번씩 실행한다. 탈락 기준은 측정 명세의 1차 비교 규칙을 따른다.
- 사고 과정 끄기는 앱 기본값(켜짐)이 모든 모델에 같게 적용된다.
- 평가는 운영 DB를 읽는다. 확인 흐름이 세션 저장소에 기록을 남길 수 있으며, 그 정리 방법은 mafest 담당과 정한다.
- 결과에는 정답표 질문이 들어 있다. 가져온 뒤 Pod와 함께 지우고, Git·공개 보고서·로그에 올리지 않는다.

```bash
kubectl --context $CTX delete -k kustomize/overlays/bench/quality-eval
```

## 3-1) 속도 측정

속도 측정 요청은 부하 생성 Pod가 보낸다(품질 평가 Pod도 측정용 vLLM에 접근하지만 순서대로 1건씩만 보낸다). 이 Pod는 측정용 노드에서 vLLM과 같은 이미지로 뜨고 GPU는 쓰지 않는다.

```bash
kubectl --context $CTX apply -k kustomize/overlays/bench/load-generator
kubectl --context $CTX -n persona-bench wait --for=condition=Ready pod -l app.kubernetes.io/name=persona-bench-load --timeout=10m
LOAD=$(kubectl --context $CTX -n persona-bench get pod -l app.kubernetes.io/name=persona-bench-load -o name)
```

**자원 확인.** 측정용 노드는 4 vCPU·16GiB다. vLLM(CPU 2·메모리 8Gi 요청), 부하 생성 Pod(CPU 0.5·메모리 1Gi 요청,
CPU 1·메모리 2Gi 상한), DaemonSet이 함께 들어가야 한다. 부하 생성 Pod가 Pending이면 아래로 남은 자원을 본다.

```bash
kubectl --context $CTX describe node $NODE | sed -n '/Allocatable:/,/Events:/p'
```

측정 중에는 노드 CPU 사용률도 같이 기록한다. vLLM의 CPU n-gram이 동시 8에서 약 1.6코어를 쓰므로, 부하 생성까지 겹쳐
CPU가 포화되면 그 결과는 GPU나 모델이 아니라 CPU에 막힌 것이다. node-exporter 지표나 `kubectl top`으로 본다.

**엔진 동작 확인(무작위 입력).** 아래는 vLLM이 요청을 받고 지표를 내는지 확인하는 용도다. **모델 선택에는 쓰지 않는다.**
n-gram은 입력에 나온 문구가 출력에 반복될 때만 효과가 있는데, 무작위 입력에는 그런 반복이 없다.

```bash
MODEL=qwen3-4b-fp8
MODEL_PATH=/models/Qwen/Qwen3-4B-Instruct-2507-FP8/8591804019c8b22094c3b5b4454e0edc05dffc98   # 띄운 프로필의 모델 경로
kubectl --context $CTX -n persona-bench exec $LOAD -- vllm bench serve \
  --backend openai-chat --base-url http://persona-vllm:8000 --endpoint /v1/chat/completions \
  --model bench/$MODEL --tokenizer $MODEL_PATH \
  --dataset-name random --random-input-len 4200 --random-output-len 256 --num-prompts 80 \
  --max-concurrency 4 --seed 0 --save-result --result-dir /tmp/results
kubectl --context $CTX -n persona-bench cp ${LOAD#pod/}:/tmp/results ./bench-results-$MODEL
```

**녹화 요청 재전송.** 모델 선택에 쓰는 속도 결과는 실제 해석 요청을 녹화해 다시 보낸 결과다. 재전송 도구와 실행 방법은
mafest 담당이 정한다(platform은 이 Pod와 접근 경로만 제공한다). 녹화 요청에는 질문 원문이 들어 있으므로 Pod의 `/tmp`에만
복사하고, 결과를 가져온 뒤 Pod와 함께 지운다. 선언, ConfigMap, 이미지, Git, 로그에 넣지 않는다.

**지표.** Grafana의 "측정용 vLLM (모델 비교)" 대시보드(UID `persona-bench-vllm`)에서 본다. 정본은 mafest-monitoring이고
`kustomize/overlays/bench/environment/bench-vllm.json`은 그 사본이다(직접 고치지 않는다). 측정용 vLLM 지표는 수집할 때
이름이 `bench_vllm:*`로 바뀌어 운영 vLLM 대시보드에 섞이지 않는다. GPU 지표는 기존 GPU 대시보드에서 측정용 노드의
instance를 골라 본다. GPU 대시보드의 instance 기본값(전체)은 두 GPU를 합쳐 보여 준다.

측정이 끝나면 결과를 가져온 뒤 부하 생성 Pod를 지운다.

```bash
kubectl --context $CTX delete -k kustomize/overlays/bench/load-generator
```

## 4) 내리기

```bash
kubectl --context $CTX delete -k kustomize/overlays/bench/serving-$MODEL
```

GPU만 비우고 받아 둔 모델은 남긴다. 측정용 namespace의 PVC를 지워도 노드 디스크의 파일은 남는다(Retain).
