terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.31.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

# ---------- VPC / Subnet discovery ----------

data "aws_vpc" "selected" {
  id      = var.vpc_id != "" ? var.vpc_id : null
  default = var.vpc_id == "" ? true : null
}

data "aws_subnets" "fallback" {
  count = length(var.subnet_ids) == 0 ? 1 : 0

  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.selected.id]
  }
}

locals {
  subnet_ids           = length(var.subnet_ids) > 0 ? var.subnet_ids : data.aws_subnets.fallback[0].ids
  allowed_client_cidrs = length(var.allowed_client_cidrs) > 0 ? var.allowed_client_cidrs : [data.aws_vpc.selected.cidr_block]
  user_home_path       = "/home/${var.sftp_user_name}"
}

resource "random_id" "suffix" {
  byte_length = 4
}
