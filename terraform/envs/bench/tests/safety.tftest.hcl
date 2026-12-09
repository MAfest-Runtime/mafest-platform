mock_provider "aws" {}

variables {
  expected_account_id = "000000000000"
  ami_id              = "ami-00000000000000000"
  availability_zone   = "ap-northeast-2a"
  vpc_cidr            = "10.82.0.0/16"
  # 합성값이지만 실제와 같은 종류의 범위를 둔다. 빈 목록이라 통과하는 상태를 테스트하지 않으려는 것이다.
  reserved_cidrs = [
    "192.168.50.0/24",
    "10.244.0.0/16",
    "10.96.0.0/12",
    "10.80.0.0/16",
    "10.90.0.0/16",
  ]
  ssh_public_key          = "ssh-ed25519 AAAATESTONLY synthetic"
  launch_review_confirmed = true
}

run "bench_node_baseline" {
  command = plan

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.bootstrap_ssh) == 0 && length(aws_vpc_security_group_ingress_rule.tailscale) == 0
    error_message = "No inbound access is permitted without explicit peer configuration."
  }

  # 운영 GPU와 같은 사양이어야 측정 결과를 운영에 옮겨 볼 수 있다.
  assert {
    condition     = aws_instance.bench.instance_type == "g6.xlarge" && aws_instance.bench.tags["Name"] == "persona-gpu-bench-01"
    error_message = "Keep the persona-gpu-bench-01 g6.xlarge node; it must match the production GPU to compare results."
  }

  assert {
    condition     = aws_instance.bench.root_block_device[0].volume_type == "gp3" && aws_instance.bench.root_block_device[0].volume_size == 100 && aws_instance.bench.root_block_device[0].encrypted && aws_instance.bench.root_block_device[0].delete_on_termination
    error_message = "Encrypted gp3 100 GiB that is deleted with the instance is required."
  }

  assert {
    condition     = aws_instance.bench.metadata_options[0].http_tokens == "required" && aws_instance.bench.metadata_options[0].http_put_response_hop_limit == 1 && aws_instance.bench.metadata_options[0].instance_metadata_tags == "disabled"
    error_message = "IMDSv2 required, hop limit 1 and metadata tags disabled are all required."
  }

  assert {
    condition     = aws_instance.bench.user_data == null
    error_message = "Do not place tailnet auth keys or join tokens in user data; it is readable from IMDS and stored in state."
  }

  # 자동 종료 타이머는 게스트 OS를 끈다. stop이어야 시간당 과금이 멈추고, terminate면 받아 둔 모델까지 사라진다.
  assert {
    condition     = aws_instance.bench.instance_initiated_shutdown_behavior == "stop"
    error_message = "A guest shutdown from the auto-stop timer must stop the instance."
  }

  assert {
    condition     = aws_instance.bench.associate_public_ip_address
    error_message = "An auto-assigned public IPv4 is the egress path; there is no NAT Gateway."
  }

  # On-Demand인지(Spot 설정이 없는지)는 여기서 단정하지 않는다. mock plan에서 instance_market_options는 값이 정해지지
  # 않아 비교가 항상 거짓이 된다. scripts/validate-bench-node-declarations.sh가 선언 파일에서 그 키워드를 막는다.

  assert {
    condition     = aws_route.internet.destination_cidr_block == "0.0.0.0/0" && aws_subnet.bench.cidr_block == "10.82.0.0/24"
    error_message = "Public subnet and default route must be configured."
  }

  assert {
    condition     = length(aws_vpc_security_group_egress_rule.outbound) == 1
    error_message = "Egress must stay a single declared rule; add one only with a separate decision."
  }
}

# ingress가 실제로 있는 상태에서 Kubernetes·vLLM 포트가 공인 경계에 열리지 않는지 본다.
# 다른 이름으로 새로 선언한 ingress는 여기서 보이지 않으므로 scripts/validate-bench-node-declarations.sh가 함께 막는다.
run "no_public_cluster_ports" {
  command = plan
  variables {
    bootstrap_ssh_cidr   = "192.0.2.1/32"
    tailscale_peer_cidrs = ["198.51.100.1/32"]
  }

  assert {
    condition = alltrue([
      for rule in concat(
        aws_vpc_security_group_ingress_rule.bootstrap_ssh[*],
        values(aws_vpc_security_group_ingress_rule.tailscale),
      ) :
      !anytrue([
        for port in [4240, 6443, 8000, 8472, 9400, 10250] :
        rule.from_port <= port && port <= rule.to_port
      ]) && (rule.from_port > 32767 || rule.to_port < 30000)
    ])
    error_message = "A public ingress rule covers a Kubernetes, vLLM, DCGM or NodePort port. That traffic belongs inside the tailnet."
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.bootstrap_ssh[0].from_port == 22 && aws_vpc_security_group_ingress_rule.bootstrap_ssh[0].cidr_ipv4 == "192.0.2.1/32" && aws_vpc_security_group_ingress_rule.tailscale["198.51.100.1/32"].ip_protocol == "udp" && aws_vpc_security_group_ingress_rule.tailscale["198.51.100.1/32"].from_port == 41641
    error_message = "Only SSH TCP 22 and Tailscale UDP 41641 from explicit /32 peers may be opened."
  }
}

run "unreviewed_launch_rejected" {
  command = plan
  variables { launch_review_confirmed = false }
  expect_failures = [aws_instance.bench]
}

# 겹침 계산은 mem-lab과 같다. 포함, 일치, 안쪽, 경계 네 방향을 본다.
run "vpc_containing_home_lan_rejected" {
  command = plan
  variables { vpc_cidr = "192.168.0.0/16" }
  expect_failures = [aws_vpc.lab]
}

run "vpc_equal_to_production_gpu_vpc_rejected" {
  command = plan
  variables { vpc_cidr = "10.80.0.0/16" }
  expect_failures = [aws_vpc.lab]
}

run "vpc_inside_service_cidr_rejected" {
  command = plan
  variables { vpc_cidr = "10.100.0.0/16" }
  expect_failures = [aws_vpc.lab]
}

run "adjacent_vpc_accepted" {
  command = plan
  variables { vpc_cidr = "10.81.0.0/16" }

  assert {
    condition     = length(local.overlapping_reserved) == 0
    error_message = "An adjacent, non-overlapping block must pass."
  }
}

run "empty_reserved_cidrs_rejected" {
  command = plan
  variables { reserved_cidrs = [] }
  expect_failures = [var.reserved_cidrs]
}

run "worldwide_ssh_rejected" {
  command = plan
  variables { bootstrap_ssh_cidr = "0.0.0.0/0" }
  expect_failures = [var.bootstrap_ssh_cidr]
}

run "worldwide_tailscale_rejected" {
  command = plan
  variables { tailscale_peer_cidrs = ["0.0.0.0/0"] }
  expect_failures = [var.tailscale_peer_cidrs]
}
