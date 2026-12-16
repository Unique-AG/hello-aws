#!/usr/bin/env python3
"""Derive the pipeline roles' action sets and render them as Terraform locals.

Why the set is the union of three sources: docs/security-baseline.md,
"Pipeline role action set".

  python3 scripts/derive-pipeline-actions.py           # rewrite the .tf
  python3 scripts/derive-pipeline-actions.py --check   # fail if stale
"""
import json, re, sys, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OBSERVED = ROOT / "scripts/pipeline-observed-actions.json"
RETAINED = ROOT / "scripts/pipeline-retained-actions.json"
OUT = ROOT / "01-bootstrap/terraform/iam-pipeline-actions.tf"
INDEX = "https://servicereference.us-east-1.amazonaws.com/"

# CloudTrail API name -> IAM action name, where they differ.
RENAME = {
    "s3": {"GetBucketCors": "GetBucketCORS", "GetBucketEncryption": "GetEncryptionConfiguration",
           "PutBucketEncryption": "PutEncryptionConfiguration",
           "DeleteBucketEncryption": "PutEncryptionConfiguration",
           "GetBucketLifecycle": "GetLifecycleConfiguration",
           "PutBucketLifecycle": "PutLifecycleConfiguration",
           "DeleteBucketLifecycle": "PutLifecycleConfiguration",
           "GetBucketReplication": "GetReplicationConfiguration",
           "DeleteBucketPublicAccessBlock": "PutBucketPublicAccessBlock"},
    # budgets has no CreateBudget/DeleteBudget/DescribeBudget IAM action.
    "budgets": {"CreateBudget": "ModifyBudget", "DeleteBudget": "ModifyBudget",
                "DescribeBudget": "ViewBudget", "DescribeNotificationsForBudget": "ViewBudget"},
}
# Teardown and lifecycle actions the noun matcher cannot reach.
EXTRA = {
    # TagResource: the keys inherit default_tags, so CreateKey sends tags.
    "kms": ["ScheduleKeyDeletion", "CancelKeyDeletion", "DisableKey", "RevokeGrant", "RetireGrant",
            "TagResource", "UntagResource"],
    # Replace is in neither MAKE nor BREAK and ModifySubnetAttribute's noun does
    # not match CreateSubnet's, so noun() cannot reach either.
    # Stop/Modify/Start: resizing the management server updates it in place.
    # ModifySecurityGroupRules: editing a rule's description updates it in place.
    # ModifyVolume: a larger disk_size resizes the root volume without replacing it.
    "ec2": ["DeleteNetworkInterface", "DeleteSnapshot", "DeleteLaunchTemplateVersions", "DeleteVolume",
            "ReplaceRoute", "ModifySubnetAttribute", "ModifySecurityGroupRules",
            "StopInstances", "StartInstances", "ModifyInstanceAttribute",
            "ModifyVolume", "DescribeVolumesModifications"],
    "elasticloadbalancing": ["RemoveTags", "AddTags"],
    "s3": ["DeleteBucket", "DeleteObject", "DeleteObjectVersion", "AbortMultipartUpload",
           "ListBucketVersions", "PutBucketLogging"],
    "secretsmanager": ["RestoreSecret", "TagResource", "UntagResource"],
    # The two Put*: a repository setting is its own API, named after the setting.
    "ecr": ["BatchDeleteImage", "DeleteLifecyclePolicy", "PutLifecyclePolicy", "GetLifecyclePolicy",
            "PutImageTagMutability", "PutImageScanningConfiguration"],
    "logs": ["DeleteLogStream"],
    "sqs": ["TagQueue", "UntagQueue", "ListQueueTags", "GetQueueUrl", "GetQueueAttributes", "ListQueues"],
    # GetSubscriptionAttributes: refreshing an email subscription reads it.
    "sns": ["Subscribe", "TagResource", "UntagResource", "ListTopics", "Unsubscribe",
            "GetSubscriptionAttributes"],
    "events": ["RemoveTargets", "DeleteRule", "ListRules"],
    "cloudwatch": ["DeleteAlarms"],
    "acm": ["DeleteCertificate", "AddTagsToCertificate", "RemoveTagsFromCertificate"],
    # The replica-count pair: scaling a replication group is its own API, and
    # its noun is the count rather than the group, so rule 2 cannot reach it.
    "elasticache": ["DeleteCacheCluster", "IncreaseReplicaCount", "DecreaseReplicaCount"],
    # CreateDBClusterSnapshot: deleting a cluster with a final snapshot calls it.
    "rds": ["DeleteDBClusterParameterGroup", "CreateDBClusterParameterGroup",
            "ModifyDBCluster", "ModifyDBInstance", "CreateDBClusterSnapshot"],
    # These policies are customer managed, so updating one is a new version
    # rather than a PutRolePolicy, and creating a tagged one needs TagPolicy.
    "iam": ["DeleteRolePolicy", "RemoveRoleFromInstanceProfile", "TagRole", "UntagRole",
            "ListRoleTags", "CreatePolicyVersion", "DeletePolicyVersion", "ListPolicyVersions",
            "TagPolicy", "UntagPolicy", "ListPolicyTags", "ListAttachedRolePolicies",
            "TagOpenIDConnectProvider", "UntagOpenIDConnectProvider",
            # The access entries look their principals up by name pattern.
            "ListRoles",
            "ListOpenIDConnectProviderTags",
            "TagInstanceProfile", "UntagInstanceProfile", "ListInstanceProfileTags",
            "UpdateOpenIDConnectProviderThumbprint",
            "PutRolePermissionsBoundary", "DeleteRolePermissionsBoundary"],
    # data.aws_ssm_parameter resolves the management server AMI.
    # The session document is a resource no CloudTrail window has seen, because
    # it did not exist. The provider reads DescribeDocumentPermission on every
    # refresh even where permissions are unset, and tag actions never appear in
    # the trail at all.
    "ssm": ["GetParameter", "GetParameters",
            "DescribeDocument", "DescribeDocumentPermission", "GetDocument",
            "CreateDocument", "UpdateDocument", "UpdateDocumentDefaultVersion",
            "DeleteDocument",
            "AddTagsToResource", "RemoveTagsFromResource", "ListTagsForResource"],
    # The noun matcher cannot reach these: CreateCluster gives "cluster",
    # UpdateClusterVersion gives "clusterversion".
    "eks": ["DeleteNodegroup", "DeletePodIdentityAssociation",
            "UpdateClusterConfig", "UpdateClusterVersion",
            "TagResource", "UntagResource"],
}
# Declared in HCL behind a feature flag, so six weeks of CloudTrail never saw them.
FLAGGED = {
    "chatbot": ["CreateSlackChannelConfiguration", "DeleteSlackChannelConfiguration",
                "UpdateSlackChannelConfiguration", "DescribeSlackChannelConfigurations",
                "TagResource", "UntagResource", "ListTagsForResource"],
    "grafana": ["CreateWorkspace", "DeleteWorkspace", "UpdateWorkspace", "DescribeWorkspace",
                "DescribeWorkspaceAuthentication", "DescribeWorkspaceConfiguration",
                "UpdateWorkspaceAuthentication", "UpdateWorkspaceConfiguration", "ListWorkspaces",
                "TagResource", "UntagResource", "ListTagsForResource", "AssociateLicense",
                "DisassociateLicense", "ListPermissions", "UpdatePermissions"],
    "ec2": ["CreateTransitGatewayVpcAttachment", "DeleteTransitGatewayVpcAttachment",
            "ModifyTransitGatewayVpcAttachment", "DescribeTransitGatewayVpcAttachments",
            "DescribeTransitGatewayAttachments", "DescribeTransitGateways"],
}
# Never logged: an authorization check, not an API call.
IMPLICIT = {"iam": ["PassRole"]}
# AWS marks these IsWrite, but a terraform refresh calls them to read an
# encrypted resource. GenerateDataKey stays a write.
READ_OVERRIDE = {"kms": {"Decrypt"}}

SOURCES = ("EXTRA", "FLAGGED", "IMPLICIT", "RENAME", "READ_OVERRIDE")

# CloudTrail records none of these: tagging is an authorization check on the
# create or update call. Granted per service, so they reach only what the
# pipeline already manages. GENERIC_TAG covers a whole service; a name-bearing
# one (TagRole) is taken only where the pipeline creates that noun.
GENERIC_TAG = ("TagResource", "UntagResource", "ListTagsForResource", "ListTagsOfResource",
               "ListTags", "CreateTags", "DeleteTags", "DescribeTags", "AddTags", "RemoveTags",
               "AddTagsToResource", "RemoveTagsFromResource")

MAKE = ("Create", "Put", "Add", "Associate", "Attach", "Register", "Allocate", "Authorize",
        "Enable", "Tag", "Run", "Import", "Request", "Initiate", "Set", "Modify", "Update")
BREAK = ("Delete", "Remove", "Disassociate", "Detach", "Deregister", "Release", "Revoke",
         "Disable", "Untag", "Terminate", "Reset")


def fetch_reference(services):
    try:
        with urllib.request.urlopen(INDEX, timeout=30) as r:
            index = {s["service"]: s["url"] for s in json.load(r)}
    except Exception as e:
        sys.exit(f"cannot reach the AWS service reference: {e}")
    ref = {}
    for svc in services:
        if svc not in index:
            sys.exit(f"service {svc!r} is not in the AWS service reference")
        with urllib.request.urlopen(index[svc], timeout=30) as r:
            ref[svc] = {a["Name"]: a["Annotations"]["Properties"] for a in json.load(r)["Actions"]}
    return ref


def noun(name):
    for verb in sorted(MAKE + BREAK, key=len, reverse=True):
        if name.startswith(verb):
            return re.sub(r"s$", "", name[len(verb):].lower())
    return None


def tag_noun(name):
    """The resource a name-bearing tag action acts on, normalised like noun()."""
    for pat in (r"(?:Tag|Untag)([A-Za-z]+)", r"List([A-Za-z]+)Tags",
                r"(?:AddTagsTo|RemoveTagsFrom)([A-Za-z]+)"):
        m = re.fullmatch(pat, name)
        if m:
            return re.sub(r"s$", "", m.group(1).lower())
    return None


def retained_actions():
    """Actions the pre-narrowing policy named outright, frozen at that commit."""
    return {(svc, a) for svc, acts in json.loads(RETAINED.read_text()).items()
            for a in acts}


def check_no_shadowed_keys():
    """A duplicate dict key drops the earlier entry silently."""
    import ast, collections
    for node in ast.walk(ast.parse(Path(__file__).read_text())):
        if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", "") in SOURCES:
            keys = [k.value for k in node.value.keys]
            dupes = [k for k, n in collections.Counter(keys).items() if n > 1]
            if dupes:
                sys.exit(f"{node.targets[0].id} has duplicate keys: {dupes}")


def derive():
    check_no_shadowed_keys()
    observed = json.loads(OBSERVED.read_text())
    services = sorted(set(observed) | set(FLAGGED) | set(IMPLICIT) |
                      {s for s, _ in retained_actions()} | set(EXTRA))
    services = [s for s in services if s not in ("organizations", "account")]
    ref = fetch_reference(services)

    final = {s: set() for s in services}
    for svc, actions in observed.items():
        for a in actions:
            a = RENAME.get(svc, {}).get(a, a)
            if a in ref[svc]:
                final[svc].add(a)
    for svc in services:  # teardown and in-place-update counterparts, by noun
        made = {noun(a) for a in final[svc] if a.startswith(MAKE) and noun(a)}
        final[svc] |= {c for c in ref[svc]
                       if (c.startswith(BREAK) or c.startswith(("Update", "Modify")))
                       and noun(c) in made}
    for svc in services:  # tag actions, which an API call never logs
        made = {noun(a) for a in final[svc] if a.startswith(MAKE) and noun(a)}
        if not made:  # the pipeline only reads here, so it tags nothing
            continue
        final[svc] |= {a for a in GENERIC_TAG if a in ref[svc]}
        final[svc] |= {c for c in ref[svc] if tag_noun(c) in made}
    for src in (EXTRA, FLAGGED, IMPLICIT):
        for svc, actions in src.items():
            for a in actions:
                if a not in ref.get(svc, {}):
                    sys.exit(f"{svc}:{a} is not a valid action")
                final[svc].add(a)
    for svc, a in retained_actions():  # never drop a deliberate grant
        if svc in ref and a in ref[svc]:
            final[svc].add(a)
    def is_read(svc, a):
        return not ref[svc][a]["IsWrite"] or a in READ_OVERRIDE.get(svc, ())

    return {s: {"read": sorted(a for a in v if is_read(s, a)),
                "write": sorted(a for a in v if not is_read(s, a))}
            for s, v in final.items() if v}


def render(final):
    def block(kind):
        out = []
        for svc in sorted(final):
            actions = final[svc][kind]
            if not actions:
                continue
            out.append(f"    # {svc}")
            line = "   "
            for a in actions:
                item = f' "{svc}:{a}",'
                if len(line) + len(item) > 96:
                    out.append(line)
                    line = "   "
                line += item
            if line.strip():
                out.append(line)
        return "\n".join(out)

    return f"""# Action sets for the GitHub Actions pipeline roles.
#
# Generated by scripts/derive-pipeline-actions.py - do not hand-edit.
# Run that script to regenerate; it explains where each action comes from.

locals {{
  # Read-only: IsWrite = false in the AWS service reference.
  pipeline_read_actions = [
{block("read")}
  ]

  # Mutating. The plan role is not granted these.
  pipeline_write_actions = [
{block("write")}
  ]
}}
"""


if __name__ == "__main__":
    rendered = render(derive())
    if "--check" in sys.argv:
        current = OUT.read_text() if OUT.exists() else ""
        if current != rendered:
            sys.exit(f"{OUT.relative_to(ROOT)} is stale - rerun "
                     "scripts/derive-pipeline-actions.py")
        print(f"{OUT.relative_to(ROOT)} is up to date")
    else:
        OUT.write_text(rendered)
        print(f"wrote {OUT.relative_to(ROOT)}")
