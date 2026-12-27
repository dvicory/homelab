import {
  to = github_repository_ruleset.protect_main
  id = "${local.repository}:9380348"
}

resource "github_repository_ruleset" "protect_main" {
  repository  = local.repository
  name        = "Prevent main force push"
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    deletion         = true
    non_fast_forward = true
  }

  lifecycle {
    prevent_destroy = true
  }
}

import {
  to = github_actions_repository_permissions.allowed
  id = local.repository
}

resource "github_actions_repository_permissions" "allowed" {
  repository           = local.repository
  enabled              = true
  allowed_actions      = "selected"
  sha_pinning_required = true

  allowed_actions_config {
    github_owned_allowed = false
    verified_allowed     = false
    patterns_allowed = [
      "Mic92/hestia/matrix@*",
      "Mic92/hestia@*",
      "actions/checkout@*",
      "actions/deploy-pages@368f82528645a54fb793d4d04e342629a3f51346",
      "actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c",
      "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333",
      "actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a",
      "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
      "cachix/cachix-action@*",
      "cachix/install-nix-action@*",
      "github/codeql-action/*@*",
      "srz-zumix/post-run-action@42756f7452b9439d0365b7e087b2c364f54209c6",
      "step-security/harden-runner@*",
      "wimpysworld/nothing-but-nix@153c2fb8300208f99a907b80563faa3258496a74",
      "wimpysworld/nothing-but-nix@b2574ec1cf1462bee0a34de0fb6ff11ad3c43cb2",
      "zizmorcore/zizmor-action@*",
    ]
  }

  lifecycle {
    prevent_destroy = true
  }
}
