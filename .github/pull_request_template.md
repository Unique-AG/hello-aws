## What changed

<!-- The change and the reason for it, in a few lines. -->

## Checks

- [ ] Terraform changes: `./scripts/validate.sh <layer> <env> true` passes, where `<layer>` is
      one of bootstrap, governance, infrastructure, data-and-ai, compute. It runs tflint,
      shellcheck, trivy and checkov only where each is installed. CI repeats tflint, trivy
      and checkov and adds `terraform validate`, but it does not run shellcheck — so shell
      scripts are only linted if you have it locally.
- [ ] No credentials, tenant names or environment-specific values are added — this repository is public

## If this goes wrong

<!-- Two things about this repository make the answer less obvious than it looks.
     A merge to main deploys nothing. A merge to deploy/sbx is the apply. So a
     revert on main leaves the cluster exactly as it is until the next advance,
     and an urgent rollback is an advance of its own, not a revert. -->

- [ ] A revert is enough
- [ ] A revert is not enough — the steps are in "What changed" above
- [ ] Something here cannot be undone — it is named in "What changed" above

<!-- A revert does not reach: data a destroy removed; a KMS key already
     scheduled for deletion; a permissions boundary, because the policy denies
     its own removal; and an Aurora cluster applied with skip_final_snapshot.
     An RDS parameter is the subtler case. The value can be put back, but a
     dynamic one applied immediately takes effect with no reboot, and putting
     the value back does not undo what happened while it was set. If the change
     touches any of these, say which. -->

### Runbook
- [ ] No registered procedure (for example docs/release-concept.md) changes how it works
- [ ] A registered procedure changes, and its runbook changes in this pull request
- [ ] Approving code owner: runbook line checked before approval
