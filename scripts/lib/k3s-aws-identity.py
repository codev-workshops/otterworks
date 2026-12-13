#!/usr/bin/env python3
import sys

import yaml


def bind_identity(pod, role):
    path = "/var/run/secrets/otterworks-aws"
    for container in pod["containers"] + pod.get("initContainers", []):
        container.setdefault("env", []).extend(
            [
                {"name": "AWS_ROLE_ARN", "value": role},
                {"name": "AWS_WEB_IDENTITY_TOKEN_FILE", "value": f"{path}/token"},
                {"name": "AWS_STS_REGIONAL_ENDPOINTS", "value": "regional"},
            ]
        )
        container.setdefault("volumeMounts", []).append(
            {"name": "aws-identity", "mountPath": path, "readOnly": True}
        )
    pod.setdefault("volumes", []).append(
        {
            "name": "aws-identity",
            "projected": {
                "sources": [
                    {"serviceAccountToken": {"path": "token", "audience": "sts.amazonaws.com"}}
                ]
            },
        }
    )


def main():
    role, = sys.argv[1:]
    documents = [doc for doc in yaml.safe_load_all(sys.stdin) if doc is not None]
    for doc in documents:
        kind = doc["kind"]
        if kind in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
            bind_identity(doc["spec"]["template"]["spec"], role)
        elif kind == "CronJob":
            bind_identity(doc["spec"]["jobTemplate"]["spec"]["template"]["spec"], role)
    yaml.safe_dump_all(documents, sys.stdout, sort_keys=False)


if __name__ == "__main__":
    main()
