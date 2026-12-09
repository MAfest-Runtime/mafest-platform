# 측정용 vLLM 적용 절차

운영 추론을 멈추지 않고 측정용 GPU 노드에서 모델을 하나씩 띄우는 절차다. **선언만 있고 적용한 적이 없다.**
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

외부 호스트는 운영에서 확인한 세 곳만 열려 있다. 다른 호스트 때문에 막히면 추측해서 열지 않고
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
- 아직 다른 Pod는 이 vLLM을 부를 수 없다. 기동은 Pod 안에서 확인한다.

```bash
kubectl --context $CTX -n persona-bench exec deploy/persona-vllm -c vllm -- python3 -c \
  'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/v1/models").read().decode())'
```

응답의 모델 이름이 `bench/qwen3-4b-fp8`이면 이 프로필이 떠 있는 것이다.

## 4) 내리기

```bash
kubectl --context $CTX delete -k kustomize/overlays/bench/serving-$MODEL
```

GPU만 비우고 받아 둔 모델은 남긴다. 측정용 namespace의 PVC를 지워도 노드 디스크의 파일은 남는다(Retain).
