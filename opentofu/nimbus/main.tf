terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.30.0"
    }
  }
}

variable "account_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.account_id))
    error_message = "Expected a 32-character lowercase hexadecimal Cloudflare account ID."
  }
}

variable "access_team_domain" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^https://[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.cloudflareaccess\\.com$", var.access_team_domain))
    error_message = "Use the full https://TEAM.cloudflareaccess.com origin without a trailing slash."
  }
}

variable "operator_email" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^[A-Za-z0-9_+.-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$", var.operator_email))
    error_message = "Specify one operator email address, not a wildcard, domain or list."
  }
}

resource "cloudflare_r2_bucket" "nimbus" {
  account_id = var.account_id
  name       = "homelab-nimbus"

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_r2_managed_domain" "nimbus" {
  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.nimbus.name
  enabled     = false
}

resource "cloudflare_d1_database" "nimbus" {
  account_id = var.account_id
  name       = "homelab-nimbus"

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_zero_trust_access_application" "admin" {
  account_id = var.account_id
  name       = "Nimbus admin"
  type       = "self_hosted"
  domain     = "nix-cache-admin.bzfx.net"
  policies = [{
    name       = "Nimbus operator"
    precedence = 1
    decision   = "allow"
    include    = [{ email = { email = var.operator_email } }]
  }]

  lifecycle {
    prevent_destroy = true
  }
}

output "nimbus" {
  value = {
    account_id         = var.account_id
    database_id        = cloudflare_d1_database.nimbus.id
    database_name      = cloudflare_d1_database.nimbus.name
    bucket_name        = cloudflare_r2_bucket.nimbus.name
    access_aud         = cloudflare_zero_trust_access_application.admin.aud
    access_team_domain = var.access_team_domain
    app_host           = cloudflare_zero_trust_access_application.admin.domain
    cache_host         = "nix-cache.bzfx.net"
  }
}
