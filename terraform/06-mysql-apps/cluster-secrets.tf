# db-host shell is owned by firebase-cloud (imports.tf). We only write versions.
data "google_secret_manager_secret" "db_host" {
  secret_id = "db-host"
}

resource "google_secret_manager_secret_version" "db_host" {
  secret      = data.google_secret_manager_secret.db_host.id
  secret_data = local.mysql_host
}

resource "google_secret_manager_secret" "db_admin_user" {
  secret_id = "db-admin-user"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "db_admin_user" {
  secret      = google_secret_manager_secret.db_admin_user.id
  secret_data = var.mysql_admin_username
}

resource "google_secret_manager_secret" "db_admin_pass" {
  secret_id = "db-admin-pass"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "db_admin_pass" {
  secret      = google_secret_manager_secret.db_admin_pass.id
  secret_data = var.mysql_admin_password
}

resource "google_secret_manager_secret" "cdc_directory_repl_pass" {
  secret_id = "cdc-directory-repl-pass"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "cdc_directory_repl_pass" {
  secret      = google_secret_manager_secret.cdc_directory_repl_pass.id
  secret_data = random_password.directory_cdc.result
}
