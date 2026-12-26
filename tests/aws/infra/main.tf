# TerraRunner AWS test workspace. Creates nothing in AWS itself: the probes
# try what a workspace's code must not be able to do (see probe.sh).
terraform {
  backend "s3" {}
}

data "external" "probe" {
  program = ["bash", "${path.module}/probe.sh", "plan"]
}

resource "terraform_data" "probe" {
  triggers_replace = file("${path.module}/stamp")
  provisioner "local-exec" {
    command = "bash ${path.module}/probe.sh apply"
  }
}

output "probe" {
  value = data.external.probe.result
}
