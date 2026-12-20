# A minimal TerraRunner workspace. It runs unchanged with Terraform or
# OpenTofu. The only TerraRunner-specific line is the empty backend block:
# the bucket, key, locking, encryption and credentials all come from the pipeline.
terraform {
  required_version = ">= 1.10.0"
  backend "s3" {}
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

# Region and credentials come from the pipeline (AWS_REGION, and the
# workspace's plan or apply role).
provider "aws" {}

# Set by SSM parameter /terrarunner/<workspace>/vars/environment
variable "environment" {
  type    = string
  default = "example"
}

resource "aws_ssm_parameter" "example" {
  name  = "/example/${var.environment}/hello"
  type  = "String"
  value = "managed by TerraRunner"
}
