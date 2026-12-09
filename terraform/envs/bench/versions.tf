terraform {
  # 다른 두 환경과 같은 하한을 쓴다. 1.7 미만에는 `terraform test`가 없어 tests/safety.tftest.hcl이
  # 실행되지 않고, 이 환경의 안전 단정이 조용히 사라진다.
  required_version = ">= 1.7.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region              = "ap-northeast-2"
  allowed_account_ids = [var.expected_account_id]

  default_tags {
    tags = {
      Project = "persona-runtime"
      # envs/prod·mem-lab과 Purpose를 다르게 둔다. 같은 계정에서 비용·자원을 조회할 때 운영 GPU와
      # 모델 비교용 GPU를 구분해야 한다.
      Purpose   = "gpu-bench-lab"
      ManagedBy = "terraform"
    }
  }
}
