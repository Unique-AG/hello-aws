#!/usr/bin/env python3
"""Check the counts in the layer READMEs against what the repo actually declares.

Several README sections are hand-written inventories of generated infrastructure:
the Pod Identity roles, the VPC endpoints, the Bedrock inference profiles and the
Argo CD app specs. Nothing forced them to agree with the Terraform, so they drifted
— in one case the same README disagreed with itself. Each check below pairs a
number in prose with the thing it claims to count.

Run from the repository root:  python3 scripts/check-docs-drift.py
Exit 0 = the docs match, exit 1 = drift, with the expected and actual values.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
failures: list[str] = []
checks = 0


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


def claim(doc: str, pattern: str, label: str) -> int | None:
    """Pull the single number a README sentence claims, or record a failure."""
    found = re.findall(pattern, read(doc))
    if len(found) != 1:
        failures.append(
            f"{label}: expected exactly one sentence matching /{pattern}/ in {doc}, "
            f"found {len(found)}. Update the pattern in this script if the wording moved."
        )
        return None
    return int(found[0])


def compare(label: str, doc_value: int | None, real_value: int, how: str) -> None:
    global checks
    if doc_value is None:
        return
    checks += 1
    if doc_value != real_value:
        failures.append(f"{label}: README says {doc_value}, {how} is {real_value}")


# --- Pod Identity roles -----------------------------------------------------
associations = sum(
    len(re.findall(r'resource\s+"aws_eks_pod_identity_association"', p.read_text(encoding="utf-8")))
    for p in (ROOT / "05-compute/terraform").glob("*.tf")
)
# The same number is stated twice in this README, in different sections, and the
# two had drifted apart. Check every place that claims it.
for pattern, label in (
    (r"(\d+) IAM roles use the `pods\.eks\.amazonaws\.com`", "Pod Identity roles (table intro)"),
    (r"\*\*Pod Identity\*\*: (\d+) roles", "Pod Identity roles (access control)"),
):
    compare(
        label,
        claim("05-compute/README.md", pattern, label),
        associations,
        "aws_eks_pod_identity_association count in 05-compute/terraform",
    )

# --- VPC interface endpoints ------------------------------------------------
endpoints_tf = read("03-infrastructure/terraform/vpc-endpoints.tf")
interface_endpoints = len(re.findall(r'vpc_endpoint_type\s*=\s*"Interface"', endpoints_tf))
compare(
    "VPC interface endpoints",
    claim("03-infrastructure/README.md", r"\*\*Interface Endpoints\*\* \((\d+)\)", "VPC interface endpoints"),
    interface_endpoints,
    "Interface aws_vpc_endpoint count in 03-infrastructure/terraform/vpc-endpoints.tf",
)

# --- Bedrock application inference profiles ---------------------------------
variables_tf = read("04-data-and-ai/terraform/variables.tf")
block = re.search(
    r'variable\s+"bedrock_inference_profiles".*?\n  default = \{\n(.*?)\n  \}\n',
    variables_tf,
    re.S,
)
if block is None:
    failures.append(
        "Bedrock profiles: could not find the bedrock_inference_profiles default block "
        "in 04-data-and-ai/terraform/variables.tf"
    )
else:
    profiles = len(re.findall(r'^\s*"[^"]+"\s*=\s*\{', block.group(1), re.M))
    compare(
        "Bedrock inference profiles",
        claim("04-data-and-ai/README.md", r"\*\*Application Inference Profiles\*\*: (\d+) profiles", "Bedrock inference profiles"),
        profiles,
        "entries in the bedrock_inference_profiles default",
    )

# --- Argo CD app specs, per category ----------------------------------------
for category in ("System", "Chat", "Conduct"):
    directory = ROOT / "06-applications/sbx/apps" / category.lower()
    if not directory.is_dir():
        failures.append(f"{category} apps: {directory.relative_to(ROOT)} does not exist")
        continue
    compare(
        f"{category} apps",
        claim("06-applications/README.md", rf"### {category} Applications \((\d+)\)", f"{category} apps"),
        len(list(directory.glob("*.yaml"))),
        f"*.yaml files in 06-applications/sbx/apps/{category.lower()}",
    )

# --- Pinned tool versions in the root README --------------------------------
# The README table is the only place a contributor is told which versions to
# install, and .github/workflows is the only place they are declared.
# Each pattern starts at the beginning of a line and refuses a `#` before the
# key, so a commented-out pin cannot be read as the live one, and tolerates
# the value being quoted.
TOOL_PINS = (
    ("terraform", ".github/workflows/tf.validate.yaml", r"^[^#\n]*?\bterraform_version:\s*['\"]?([\d.]+)"),
    ("tflint", ".github/workflows/tf.validate.yaml", r"^[^#\n]*?\btflint_version:\s*['\"]?(v[\d.]+)"),
    ("trivy", ".github/workflows/tf.validate.yaml", r"(?s)trivy-action@.{0,400}?\n\s+version:\s*['\"]?(v[\d.]+)"),
    # Declared in the workflow today; moves to the pinned requirements input
    # when checkov is installed from a lock file.
    ("checkov", ("scripts/checkov-requirements.in", ".github/workflows/tf.validate.yaml"), r"^[^#\n]*?\bcheckov==([\d.]+)"),
    ("helm", ".github/workflows/charts.validate.yaml", r"(?s)setup-helm@.{0,400}?\n\s+version:\s*['\"]?(v[\d.]+)"),
    ("kubeconform", ".github/workflows/charts.validate.yaml", r"^[^#\n]*?\bKUBECONFORM_VERSION:\s*['\"]?(v[\d.]+)"),
    ("gitleaks", ".github/workflows/secret.scan.yaml", r"^[^#\n]*?\bGITLEAKS_VERSION:\s*['\"]?([\d.]+)"),
    ("shellcheck", ".github/workflows/shell.validate.yaml", r"^[^#\n]*?\bSHELLCHECK_VERSION:\s*['\"]?(v[\d.]+)"),
)
for tool, sources, pattern in TOOL_PINS:
    if isinstance(sources, str):
        sources = (sources,)
    workflow = next((c for c in sources if (ROOT / c).exists()), sources[-1])
    if not (ROOT / workflow).exists():
        failures.append(f"{tool} pin: none of {sources} exists")
        continue
    real = re.findall(pattern, read(workflow), re.M)
    if len(real) != 1:
        failures.append(
            f"{tool} pin: expected exactly one match for /{pattern}/ in {workflow}, found {len(real)}"
        )
        continue
    documented = re.findall(rf"^\| {re.escape(tool)} \| ([^|]+?) \|", read("README.md"), re.M)
    if len(documented) != 1:
        failures.append(
            f"{tool} pin: expected exactly one row for it in the README version table, found {len(documented)}"
        )
        continue
    checks += 1
    if documented[0] != real[0]:
        failures.append(f"{tool} pin: README says {documented[0]}, {workflow} pins {real[0]}")

if failures:
    print("Documentation drift:\n")
    for f in failures:
        print(f"  - {f}")
    print(f"\n{len(failures)} problem(s). Update the README, or the repo, so they agree.")
    sys.exit(1)

print(f"All {checks} documented counts match the repository.")
