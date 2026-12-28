# A small private instance that forwards connections to the database. It has no public address and
# no inbound rules: connections go through Session Manager, which checks the caller's IAM permissions.
# An EC2 Instance Connect Endpoint would also work, but AWS creates its network interface without our
# tags, so an organization policy that requires tags blocks it.

data "aws_ssm_parameter" "amazon_linux" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

data "aws_iam_policy_document" "bastion_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

# The minimum for Session Manager. These actions don't support resource-level permissions.
data "aws_iam_policy_document" "bastion" {
  statement {
    actions = [
      "ssm:UpdateInstanceInformation",
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role" "bastion" {
  name               = "${local.name_prefix}-bastion"
  assume_role_policy = data.aws_iam_policy_document.bastion_trust.json
}

resource "aws_iam_role_policy" "bastion" {
  name   = "session-manager"
  role   = aws_iam_role.bastion.id
  policy = data.aws_iam_policy_document.bastion.json
}

resource "aws_iam_instance_profile" "bastion" {
  name = "${local.name_prefix}-bastion"
  role = aws_iam_role.bastion.name
}

resource "aws_instance" "bastion" {
  ami                    = data.aws_ssm_parameter.amazon_linux.insecure_value
  instance_type          = "t4g.nano"
  subnet_id              = aws_subnet.private[local.azs[0]].id
  iam_instance_profile   = aws_iam_instance_profile.bastion.name
  vpc_security_group_ids = [aws_security_group.database_client.id]

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
  }

  tags = { Name = "${local.name_prefix}-bastion" }

  # The Systems Manager agent registers at boot, so its permissions and route must exist first.
  depends_on = [
    aws_iam_role_policy.bastion,
    aws_vpc_endpoint.interface,
    aws_vpc_security_group_ingress_rule.endpoints,
  ]

  lifecycle {
    ignore_changes = [ami] # a new Amazon Linux release shouldn't replace the instance
  }
}
