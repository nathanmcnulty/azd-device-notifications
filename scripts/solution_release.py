"""Reference 4d24e55 solution release generator with optional notice attachment."""
import json
import os
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


NUMBER = r"(?:0|[1-9][0-9]*)"
CORE_VERSION = rf"{NUMBER}\.{NUMBER}\.{NUMBER}"
IDENTIFIER = rf"(?:{NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
VERSION = rf"{CORE_VERSION}(?:-{IDENTIFIER}(?:\.{IDENTIFIER})*)?"


def semver(value):
    if not re.fullmatch(VERSION, value):
        raise ValueError("Expected a semantic version")
    return tuple(map(int, value.split("-", 1)[0].split(".")))


def release(version, revision, impact, notes):
    target = semver(version)
    if not notes.strip() or impact not in {"routine", "configuration", "permissions", "both", "review"}:
        raise ValueError("Describe the changes and select their impact")
    target_tag = f"v{version}"
    tag_ref = f"refs/tags/{target_tag}"
    if not re.fullmatch(r"[0-9a-f]{40}", revision) or git("rev-parse", "--verify", "HEAD^{commit}") != revision:
        raise ValueError("Expected the exact checked-out commit")
    if git("rev-parse", "--verify", f"{tag_ref}^{{commit}}") != revision:
        raise ValueError("The release tag must point to the checked-out commit")

    tags = [tag for tag in git("tag", "--list", "v*").splitlines()
            if tag != target_tag and re.fullmatch(rf"v{CORE_VERSION}", tag)]
    transitions = []
    if tags:
        previous = max(tags, key=lambda tag: semver(tag[1:]))
        base = semver(previous[1:])
        if base >= target:
            raise ValueError("Select a version newer than the previous stable tag")
        previous_ref = f"refs/tags/{previous}"
        git("merge-base", "--is-ancestor", previous_ref, revision)
        changed = set(git("diff", "--name-only", previous_ref, revision).splitlines())
        transitions.append({
            "from": previous[1:],
            "breaking": impact == "review" or target[0] != base[0],
            "permissionsChanged": impact in {"permissions", "both"} or "azd-permissions.json" in changed,
            "configurationChanged": impact in {"configuration", "both"} or any(
                path.startswith("infra/")
                or path in {"azd-gui.json", "scripts/Configuration.Validation.psm1"}
                for path in changed
            ),
            "notes": notes,
        })
    # Earlier versions have no declared direct transition and require manual review.
    return {"schemaVersion": 1, "version": version, "transitions": transitions}


def template_notice(version, revision):
    # Existing publishers also build prereleases and historical tags whose
    # version is not declared by the shipped azd template.
    if not re.fullmatch(CORE_VERSION, version):
        return None
    template = git("show", f"{revision}:azure.yaml")
    versions = re.findall(r"^  template: [a-zA-Z0-9_-]+@([^\s]+)\s*$", template, re.MULTILINE)
    if versions != [version]:
        return None
    return release(
        version, revision, "routine",
        "Review the release notes, configuration, and permissions before applying this update.",
    )


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--template-notice":
        notice = template_notice(*sys.argv[2:])
        if notice is not None:
            print(json.dumps(notice))
    else:
        print(json.dumps(release(*sys.argv[1:], os.environ["NOTES"])))
