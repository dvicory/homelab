# Stage these separately from the existing pull-request rule. Enable each only
# after its affected branches are ready and the operator approves activation.
resource "github_repository_ruleset" "require_ci" {
  repository  = local.repository
  name        = "Require CI on main"
  target      = "branch"
  enforcement = "disabled"

  conditions {
    ref_name {
      include = ["refs/heads/main"]
      exclude = []
    }
  }

  rules {
    required_status_checks {
      strict_required_status_checks_policy = true
      required_check {
        context        = "Required CI"
        integration_id = 15368 # GitHub Actions
      }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# The GitHub provider doesn't expose Actions policies. Specify ~ALL on updates
# too: omitting the condition would preserve a narrower remote scope.
resource "restapi_object" "require_lockfile" {
  path = "/repos/${local.owner}/${local.repository}/actions/policies"
  data = jsonencode({
    name        = "Require the Actions lockfile"
    enforcement = "disabled"
    conditions  = { workflow_path = { include = ["~ALL"], exclude = [] } }
    rules       = [{ type = "require_lockfile" }]
  })
  # Ignore only GitHub metadata. ignore_server_additions also hides policy drift.
  ignore_changes_to = ["id", "node_id", "source", "source_type", "target", "created_at", "updated_at", "_links"]

  lifecycle {
    prevent_destroy = true
  }
}
