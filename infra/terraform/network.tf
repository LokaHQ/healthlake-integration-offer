# Private only: no internet gateway or NAT.
# AWS services are reached through VPC endpoints. The commented parts are for DMS.

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_hostnames = true
  enable_dns_support   = true

  tags = { Name = local.name_prefix }
}

resource "aws_subnet" "private" {
  for_each = { for index, az in local.azs : az => index }

  vpc_id            = aws_vpc.main.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, each.value)

  tags = { Name = "${local.name_prefix}-private-${each.key}" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${local.name_prefix}-private" }
}

resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private.id
}

# --- Security groups ---

resource "aws_security_group" "database" {
  name        = "${local.name_prefix}-database"
  description = "Source PostgreSQL database"
  vpc_id      = aws_vpc.main.id
}

# resource "aws_security_group" "dms" {
#   name        = "${local.name_prefix}-dms"
#   description = "DMS replication instance"
#   vpc_id      = aws_vpc.main.id
# }

resource "aws_security_group" "database_client" {
  name        = "${local.name_prefix}-database-client"
  description = "Attach to anything else that needs the database, such as the bastion"
  vpc_id      = aws_vpc.main.id
}

resource "aws_security_group" "endpoints" {
  name        = "${local.name_prefix}-endpoints"
  description = "Interface VPC endpoints"
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "database" {
  for_each = {
    # dms    = aws_security_group.dms.id
    client = aws_security_group.database_client.id
  }

  security_group_id            = aws_security_group.database.id
  description                  = "PostgreSQL from ${each.key}"
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_vpc_security_group_ingress_rule" "endpoints" {
  security_group_id = aws_security_group.endpoints.id
  description       = "HTTPS from the VPC"
  cidr_ipv4         = aws_vpc.main.cidr_block
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "all" {
  for_each = {
    # dms    = aws_security_group.dms.id
    client = aws_security_group.database_client.id
  }

  security_group_id = each.value
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# --- VPC endpoints ---

resource "aws_vpc_endpoint" "interface" {
  for_each = toset(concat(
    ["ssm", "ssmmessages"], # bastion
    # ["kinesis-streams", "secretsmanager"], # DMS
    var.write_back_function ? ["healthlake"] : [],
  ))

  vpc_id              = aws_vpc.main.id
  service_name        = "com.amazonaws.${var.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  security_group_ids  = [aws_security_group.endpoints.id]

  # One zone, the one the bastion and DMS run in: endpoints bill per zone.
  subnet_ids = [aws_subnet.private[local.azs[0]].id]

  tags = { Name = "${local.name_prefix}-${each.key}" }
}

# Not used yet: uncomment with dms.tf.
# resource "aws_vpc_endpoint" "s3" {
#   vpc_id            = aws_vpc.main.id
#   service_name      = "com.amazonaws.${var.region}.s3"
#   vpc_endpoint_type = "Gateway"
#   route_table_ids   = [aws_route_table.private.id]
#
#   tags = { Name = "${local.name_prefix}-s3" }
# }
