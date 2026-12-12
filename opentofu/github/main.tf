terraform {
  required_version = ">= 1.12, < 2.0"

  # Both OpenTofu and the snapshot command use AWS_ENDPOINT_URL_S3.
  backend "s3" {
    bucket                      = "homelab-tofu-state"
    key                         = "github/terraform.tfstate"
    region                      = "auto"
    use_lockfile                = true
    use_path_style              = true
    skip_region_validation      = true
    skip_credentials_validation = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }

  encryption {
    key_provider "pbkdf2" "github" {
      # 1.12.6 panics on file() errors. PBKDF2 rejects an empty passphrase.
      passphrase = try(trimspace(file(pathexpand("~/.config/homelab/opentofu/github.passphrase"))), "")
    }
    method "aes_gcm" "github" {
      keys = key_provider.pbkdf2.github
    }
    state {
      method   = method.aes_gcm.github
      enforced = true
    }
    plan {
      method   = method.aes_gcm.github
      enforced = true
    }
  }

  required_providers {
    github = {
      source  = "integrations/github"
      version = "6.13.0"
    }
    restapi = {
      source  = "mastercard/restapi"
      version = "3.0.0"
    }
  }
}

locals {
  owner      = "dvicory"
  repository = "homelab"
}

provider "github" {
  owner = local.owner
}

provider "restapi" {
  uri                  = "https://api.github.com"
  insecure             = false
  write_returns_object = true
  headers = {
    Accept                 = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2026-03-10"
  }
}
