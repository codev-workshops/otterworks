#!/usr/bin/env python3
import argparse
import base64
import json
import subprocess

from importlib import import_module


bind_identity = import_module("lib.k3s-aws-identity").bind_identity


def kube(config, *args, **kwargs):
    return subprocess.run(
        ["kubectl", "--kubeconfig", config, *args], check=True, **kwargs
    )


def get(config, *args):
    return json.loads(kube(config, "get", *args, "-o", "json", capture_output=True).stdout)


def clean(item, source_db, roles):
    metadata = item["metadata"]
    for key in ("uid", "resourceVersion", "generation", "creationTimestamp", "managedFields", "ownerReferences", "finalizers"):
        metadata.pop(key, None)
    metadata.get("annotations", {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
    item.pop("status", None)
    kind = item["kind"]
    spec = item.get("spec", {})
    pg = "postgres.otterworks-platform.svc.cluster.local"
    if kind == "Service":
        if spec.get("type") not in ("ClusterIP", "ExternalName", None):
            raise ValueError(f"not an internal service: {metadata['name']}")
        if spec.get("clusterIP") != "None":
            spec.pop("clusterIP", None)
            spec.pop("clusterIPs", None)
        for key in ("ipFamilies", "ipFamilyPolicy", "internalTrafficPolicy"):
            spec.pop(key, None)
    if kind == "ConfigMap":
        item["data"] = {k: v.replace(source_db, pg) for k, v in item.get("data", {}).items()}
    if kind == "Secret" and item["type"] != "helm.sh/release.v1":
        for key, value in item.get("data", {}).items():
            new = base64.b64decode(value).replace(source_db.encode(), pg.encode())
            item["data"][key] = base64.b64encode(new).decode()
    if kind in ("Deployment", "StatefulSet"):
        pod = spec["template"]["spec"]
        if role := roles.get(pod.get("serviceAccountName")):
            bind_identity(pod, role)
        for container in pod["containers"] + pod.get("initContainers", []):
            for env in container.get("env", []):
                if "value" in env:
                    env["value"] = env["value"].replace(source_db, pg)
    return item


def allowed(item):
    kind = item["kind"]
    name = item["metadata"]["name"]
    if kind == "ConfigMap" and name == "kube-root-ca.crt":
        return False
    if kind == "ServiceAccount" and name == "default":
        return False
    return not (kind == "Secret" and item["type"] == "kubernetes.io/service-account-token")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--destination", required=True)
    parser.add_argument("--source-db", required=True)
    parser.add_argument("--wake", action="store_true")
    parser.add_argument("namespace")
    args = parser.parse_args()
    if args.source == args.destination:
        parser.error("source and destination must be different kubeconfigs")
    ns = args.namespace
    guide = get(args.source, "namespace", ns)
    objects = get(
        args.source,
        "serviceaccount,role,rolebinding,configmap,secret,networkpolicy,resourcequota,limitrange,service,ingress,deployment,statefulset",
        "-n", ns,
    )["items"]
    roles = {
        item["metadata"]["name"]: role
        for item in objects if item["kind"] == "ServiceAccount"
        if (role := item["metadata"].get("annotations", {}).get("eks.amazonaws.com/role-arn"))
    }
    kube(args.destination, "create", "-f", "-", input=json.dumps(clean(guide, args.source_db, roles)).encode())
    items = []
    for obj in objects:
        if allowed(obj):
            obj = clean(obj, args.source_db, roles)
            if args.wake and obj["kind"] == "Deployment":
                obj["spec"]["replicas"] = max(1, obj["spec"].get("replicas", 1))
            items.append(obj)
    kube(args.destination, "create", "-f", "-", input=json.dumps({"apiVersion":"v1","kind":"List","items":items}).encode())


if __name__ == "__main__":
    main()
