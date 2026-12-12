terraform {
  required_version = ">= 1.12, < 2.0"

  backend "local" {
    path          = pathexpand("~/.local/state/homelab/opentofu/github/terraform.tfstate")
    workspace_dir = pathexpand("~/.local/state/homelab/opentofu/github/workspaces")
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
