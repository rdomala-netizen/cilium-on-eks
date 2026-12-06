"""Remove the envoy-not-ready taint once Cilium AND cilium-envoy are Ready on this node.

The Cilium operator removes node.cilium.io/agent-not-ready as soon as the agent is Ready,
without waiting for Envoy. Pods that rely on L7 policies, Gateway API or Ingress can then
start on a node where Envoy isn't running yet. Karpenter nodes get a second startup taint;
this script removes it only when both are Ready, and logs how long that took.

Standard library only; talks to the API server with the pod's service account token.
"""
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

API = "https://kubernetes.default.svc"
SA = "/var/run/secrets/kubernetes.io/serviceaccount"
NODE = os.environ["NODE_NAME"]
KEY = os.environ.get("TAINT_KEY", "cilium-on-eks/envoy-not-ready")

TOKEN = open(f"{SA}/token").read().strip()
CTX = ssl.create_default_context(cafile=f"{SA}/ca.crt")


def call(method, path, body=None, content_type="application/json"):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method)
    req.add_header("Authorization", f"Bearer {TOKEN}")
    if data is not None:
        req.add_header("Content-Type", content_type)
    with urllib.request.urlopen(req, context=CTX, timeout=10) as resp:
        return json.load(resp)


def pod_ready(label):
    path = (f"/api/v1/namespaces/kube-system/pods?labelSelector={label}"
            f"&fieldSelector=spec.nodeName%3D{NODE}")
    for pod in call("GET", path).get("items", []):
        conditions = pod.get("status", {}).get("conditions", [])
        if any(c["type"] == "Ready" and c["status"] == "True" for c in conditions):
            return True
    return False


def main():
    start = time.time()
    while True:
        try:
            if pod_ready("k8s-app%3Dcilium") and pod_ready("k8s-app%3Dcilium-envoy"):
                break
        except (urllib.error.URLError, OSError) as err:
            print(f"{NODE}: API not reachable yet ({err}), retrying", flush=True)
        time.sleep(2)
    waited = int(time.time() - start)

    for _ in range(10):  # retry on update conflicts
        node = call("GET", f"/api/v1/nodes/{NODE}")
        taints = node["spec"].get("taints") or []
        remaining = [t for t in taints if t["key"] != KEY]
        if len(remaining) == len(taints):
            print(f"{NODE}: cilium and cilium-envoy Ready after {waited}s; taint {KEY} not present", flush=True)
            return
        patch = {"metadata": {"resourceVersion": node["metadata"]["resourceVersion"]},
                 "spec": {"taints": remaining}}
        try:
            call("PATCH", f"/api/v1/nodes/{NODE}", patch, "application/merge-patch+json")
            print(f"{NODE}: cilium and cilium-envoy Ready after {waited}s; removed taint {KEY}", flush=True)
            return
        except urllib.error.HTTPError as err:
            if err.code != 409:
                raise
            time.sleep(1)
    sys.exit(f"{NODE}: could not remove taint {KEY} after repeated conflicts")


if __name__ == "__main__":
    main()
