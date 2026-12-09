locals {
  # 운영 GPU(envs/prod)와 같은 사양으로 고정한다. 사양이 다르면 측정 결과를 운영에 옮겨 볼 수 없으므로
  # 변수로 두지 않는다.
  bench_node_name       = "persona-gpu-bench-01"
  bench_instance_type   = "g6.xlarge"
  bench_root_volume_gib = 100

  # 아웃바운드 규칙을 한 곳에 모은다. tests/safety.tftest.hcl이 항목 수를 단정하므로 조용히 늘어나지 않는다.
  bench_egress_rules = {
    all_outbound = {
      ip_protocol = "-1"
      cidr_ipv4   = "0.0.0.0/0"
      description = "Package and model downloads, Tailscale coordination and DERP; egress is not filtered in this lab"
    }
  }
}

# ── VPC CIDR 겹침 게이트 ──────────────────────────────────────────────────────
#
# Terraform 1.14에는 두 CIDR의 겹침을 판정하는 함수가 없다(`cidrcontains`는 존재하지 않고,
# `cidrsubnets`·`cidrhost`는 한 블록 안을 계산할 뿐이다). 그래서 각 블록을 [시작, 시작+크기)
# 정수 구간으로 바꿔 직접 비교한다. 두 구간은 `a_start < b_end && b_start < a_end`일 때,
# 그리고 그때만 겹친다.
#
# `cidrhost(c, 0)`을 쓰는 이유: prefix 뒤에 호스트 비트가 남은 표기(예: 10.244.5.0/16)를
# 블록의 첫 주소로 정규화한다. 입력을 그대로 쪼개면 그런 표기에서 시작 주소를 잘못 읽는다.
#
# **이 게이트가 증명하는 것과 증명하지 않는 것**
# - 증명한다: 선언된 `vpc_cidr`가 `reserved_cidrs`의 어떤 항목과도 주소 구간이 겹치지 않는다.
# - 증명하지 않는다: 실제 라우팅이 성립한다는 것. 이것은 **입력된 목록**과의 비교이며 tailnet
#   광고 경로나 홈 라우터의 실제 테이블을 읽지 않는다. 목록에서 빠진 경로와의 충돌은 잡지
#   못한다. 그래서 `reserved_cidrs`를 필수 변수로 두고 네 항목을 모두 받는다.
locals {
  # vpc_cidr와 reserved_cidrs를 한 번에 정수 변환한다. map이라 중복 항목은 자연히 합쳐진다.
  cidr_candidates = distinct(concat([var.vpc_cidr], var.reserved_cidrs))

  cidr_start = {
    for c in local.cidr_candidates :
    c => sum([for i, octet in split(".", cidrhost(c, 0)) : tonumber(octet) * pow(256, 3 - i)])
  }

  cidr_size = {
    for c in local.cidr_candidates :
    c => pow(2, 32 - tonumber(split("/", c)[1]))
  }

  overlapping_reserved = [
    for c in var.reserved_cidrs : c
    if local.cidr_start[var.vpc_cidr] < local.cidr_start[c] + local.cidr_size[c]
    && local.cidr_start[c] < local.cidr_start[var.vpc_cidr] + local.cidr_size[var.vpc_cidr]
  ]
}

data "aws_ami" "ubuntu" {
  owners = ["099720109477"] # Canonical, commercial AWS partition.

  # 이 data source는 "최신 AMI 찾기"가 아니다. 이미 고정한 var.ami_id가 정말로 Canonical의
  # Ubuntu 24.04 amd64 서버 이미지인지 확인한다. 운영 GPU 노드의 Ansible 절차가 이 OS를 전제한다.
  filter {
    name   = "image-id"
    values = [var.ami_id]
  }
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }
}

resource "aws_vpc" "lab" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "persona-gpu-bench-lab" }

  # 겹침 판정을 VPC에 붙인다. CIDR을 선언하는 자원이 여기이고, 인스턴스보다 먼저 평가되어
  # 잘못된 주소 계획이 plan 단계에서 멈춘다.
  lifecycle {
    precondition {
      condition = length(local.overlapping_reserved) == 0
      error_message = format(
        "vpc_cidr %s overlaps reserved ranges: %s. Pick a block outside every listed range; do not narrow reserved_cidrs to pass this gate.",
        var.vpc_cidr,
        join(", ", local.overlapping_reserved),
      )
    }
  }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = "persona-gpu-bench-lab" }
}

resource "aws_subnet" "bench" {
  vpc_id            = aws_vpc.lab.id
  availability_zone = var.availability_zone
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 0)
  # 인스턴스에서만 선택적으로 공인 IP를 붙인다. subnet 기본값으로 켜 두면 이 subnet에
  # 나중에 추가되는 자원까지 자동으로 공인 주소를 갖는다.
  map_public_ip_on_launch = false
  tags                    = { Name = "persona-gpu-bench-public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = "persona-gpu-bench-public" }
}

resource "aws_route" "internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.lab.id
}

resource "aws_route_table_association" "bench" {
  subnet_id      = aws_subnet.bench.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "bench" {
  name_prefix = "persona-gpu-bench-"
  description = "No public Kubernetes or vLLM ingress; optional bootstrap SSH and Tailscale transport only"
  vpc_id      = aws_vpc.lab.id
  tags        = { Name = "persona-gpu-bench" }
}

# Egress rules are declared only through this collection, so a test can count them.
#
# Same limit as envs/prod and mem-lab: `terraform test` can assert the size of this map, but it cannot
# enumerate resources it was not told about, so a separately named egress rule stays invisible
# to it. The collection is a convention and the test checks the convention holds.
resource "aws_vpc_security_group_egress_rule" "outbound" {
  for_each = local.bench_egress_rules

  security_group_id = aws_security_group.bench.id
  ip_protocol       = each.value.ip_protocol
  cidr_ipv4         = each.value.cidr_ipv4
  description       = each.value.description
}

# ── Inbound ──────────────────────────────────────────────────────────────────
#
# 아래 두 규칙이 이 환경에 선언된 inbound의 **전부**다. 기본값으로는 둘 다 0개가 되어
# public inbound가 완전히 닫힌다.
#
# Kubernetes 포트(API 6443, kubelet 10250, Cilium VXLAN 8472·health 4240, NodePort
# 30000-32767)를 여는 규칙은 **선언하지 않으며, 변수로도 열 수 없다.** 그 트래픽은 tailnet
# 안에서만 흐른다 — 노드가 tailnet에 붙으면 WireGuard 터널 안에서 오가므로 VPC security
# group에 구멍을 낼 이유가 없다. 공인 경계에 6443을 열면 클러스터 API가 인터넷에 노출된다.
# vLLM 8000과 DCGM 9400도 같다. tests/safety.tftest.hcl과 scripts/validate-bench-node-declarations.sh가
# 두 방향으로 검사한다.
resource "aws_vpc_security_group_ingress_rule" "bootstrap_ssh" {
  count             = var.bootstrap_ssh_cidr == null ? 0 : 1
  security_group_id = aws_security_group.bench.id
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = var.bootstrap_ssh_cidr
  description       = "Temporary administrator access; remove after verified tailnet access"
}

resource "aws_vpc_security_group_ingress_rule" "tailscale" {
  for_each          = var.tailscale_peer_cidrs
  security_group_id = aws_security_group.bench.id
  ip_protocol       = "udp"
  from_port         = 41641
  to_port           = 41641
  cidr_ipv4         = each.value
  description       = "Encrypted Tailscale transport from a reviewed public peer address"
}

resource "aws_key_pair" "bootstrap" {
  key_name_prefix = "persona-gpu-bench-"
  public_key      = trimspace(var.ssh_public_key)
}

resource "aws_instance" "bench" {
  ami           = data.aws_ami.ubuntu.id
  instance_type = local.bench_instance_type
  subnet_id     = aws_subnet.bench.id
  # 공인 IP는 송신 경로(모델 다운로드, Tailscale)를 위한 것이다. NAT Gateway를 두지 않고, inbound는 위
  # security group이 막는다. EIP를 두지 않으므로 stop/start 뒤 주소가 바뀌며, 중지 중 EIP 요금도 없다.
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.bench.id]
  key_name                    = aws_key_pair.bootstrap.key_name
  # 자동 종료 타이머(ansible/gpu-node/playbooks/50-bench-auto-stop.yml)는 게스트 OS를 끈다. stop이어야
  # 시간당 과금이 멈추고 받아 둔 모델이 남는다. terminate는 terraform destroy로만 한다.
  instance_initiated_shutdown_behavior = "stop"

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
    # hop limit 1: container가 instance metadata service에 도달하지 못하게 한다.
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = local.bench_root_volume_gib
    iops        = 3000
    throughput  = 125
    encrypted   = true
    # 회차가 끝나면 받아 둔 모델과 함께 지운다. 이 노드에는 유일한 원본을 두지 않는다.
    delete_on_termination = true
  }

  # user_data를 두지 않는다. IMDS로 평문 조회되고 state에도 남으므로 tailnet auth key나 join token을
  # 넣을 자리가 아니다. OS 준비는 ansible/gpu-node가 SSH로 한다.

  lifecycle {
    # **prevent_destroy를 일부러 두지 않는다.** 회차가 끝나면 terraform destroy로 지우는 것이 정상 수명주기다.
    # 실수로 지우는 것을 막는 장치는 종료 절차의 "측정 Pod 없음 확인" 단계다.
    precondition {
      condition     = var.launch_review_confirmed
      error_message = "Launch review is incomplete. Confirm Seoul G/VT quota >=8 vCPU together with the production GPU, g6.xlarge offering in the AZ, AMI, reserved_cidrs read from the live cluster, hourly cost, auto-stop and the teardown procedure before planning a launch."
    }
  }

  depends_on = [aws_route.internet, aws_route_table_association.bench]
  tags       = { Name = local.bench_node_name }
}
