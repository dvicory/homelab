terraform {
  required_version = ">= 1.12, < 2.0"

  # AWS_ENDPOINT_URL_S3 selects the state account's R2 endpoint.
  backend "s3" {
    bucket                      = "homelab-tofu-state"
    key                         = "nimbus/terraform.tfstate"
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
    key_provider "pbkdf2" "nimbus" {
      # 1.12.6 panics on file() errors. PBKDF2 rejects an empty passphrase.
      passphrase = try(trimspace(file(pathexpand("~/.config/homelab/opentofu/nimbus.passphrase"))), "")
    }
    method "aes_gcm" "nimbus" {
      keys = key_provider.pbkdf2.nimbus
    }
    state {
      method   = method.aes_gcm.nimbus
      enforced = true
    }
    plan {
      method   = method.aes_gcm.nimbus
      enforced = true
    }
  }
}
