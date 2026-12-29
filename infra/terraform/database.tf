# Source database. The password is generated at apply time and never stored in state.

ephemeral "random_password" "database" {
  length  = 32
  special = false
}

resource "aws_db_subnet_group" "main" {
  name       = local.name_prefix
  subnet_ids = [for subnet in aws_subnet.private : subnet.id]
}

resource "aws_db_parameter_group" "main" {
  name_prefix = "${local.name_prefix}-"
  family      = "postgres${split(".", var.db_engine_version)[0]}"
  description = "Logical replication for DMS CDC"

  parameter {
    name         = "rds.logical_replication"
    value        = "1"
    apply_method = "pending-reboot"
  }

  # Caps the WAL (in MB) a stopped DMS task can hold, so it can't fill the disk. Past the cap the
  # replication slot is lost and the task has to be started again from a new position.
  parameter {
    name  = "max_slot_wal_keep_size"
    value = tostring(var.db_allocated_storage * 1024 / 2)
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_db_instance" "main" {
  identifier     = local.name_prefix
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class
  db_name        = var.db_name
  port           = 5432

  username            = var.db_username
  password_wo         = ephemeral.random_password.database.result
  password_wo_version = var.db_password_version

  allocated_storage = var.db_allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  parameter_group_name   = aws_db_parameter_group.main.name
  vpc_security_group_ids = [aws_security_group.database.id]

  # The write-back signs in with IAM tokens instead of a password. See write_back.tf.
  iam_database_authentication_enabled = true

  availability_zone   = local.azs[0]
  publicly_accessible = false

  # Disposable synthetic data: no backups, and destroy leaves nothing behind.
  apply_immediately       = true
  backup_retention_period = 0
  deletion_protection     = false
  skip_final_snapshot     = true
}

# DMS needs the host and port in the secret, which the RDS-managed secret doesn't have.
resource "aws_secretsmanager_secret" "database" {
  name_prefix             = "${local.name_prefix}-database-"
  description             = "Source database connection for DMS"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "database" {
  secret_id = aws_secretsmanager_secret.database.id

  secret_string_wo = jsonencode({
    username = var.db_username
    password = ephemeral.random_password.database.result
    host     = aws_db_instance.main.address
    port     = aws_db_instance.main.port
  })
  secret_string_wo_version = var.db_password_version
}
