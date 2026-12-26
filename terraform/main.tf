terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 6.0, < 7.0" }
  }
  
  backend "s3" {
    key          = "secure-supply-chain/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}

# Resources go in the sandbox account, through the landing zone's access role
provider "aws" {
  region  = var.region
  profile = "lz-sandbox"
  default_tags {
    tags = { Project = "secure-supply-chain", ManagedBy = "terraform" }
  }
}

data "aws_caller_identity" "current" {}