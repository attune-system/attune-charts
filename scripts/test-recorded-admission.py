#!/usr/bin/env python3
"""Exercise per-boot Secrets and the quiescent Helm revision."""
from copy import deepcopy
from pathlib import Path
import subprocess
import unittest

import yaml

CHART = Path(__file__).resolve().parents[1] / "charts" / "attune"
PROFILE = {
    "security": {"existingSecret": "infrastructure"},
    "database": {"host": "pg.example.invalid", "postgresql": {"enabled": False}},
    "corePack": {"deploymentTokenSecret": "core-registrar"},
    "api": {"replicaCount": 2},
    "executor": {"nodeSelector": {"kubernetes.io/hostname": "executor-node"}},
    "sensorWorkers": [{"name": "default", "image": "runtime:fixture",
                       "apiUrl": "https://attune.example.invalid",
                       "nodeSelector": {"example.invalid/sandbox": "enabled"},
                       "bubblewrapProfiles": {"appArmor": "test-app-armor", "seccomp": "attune/bubblewrap.json"},
                       "env": [{"name": "ATTUNE_WORKLOAD_SANDBOX", "value": "bubblewrap"}]}],
    "recordedAdmission": {"enabled": True, "sharedSecret": "common",
                          "generation": "dd30b100-000b-42b5-8ba0-5bd9b57ce408",
                          "caSecret": "postgres-ca", "readinessSecret": "recorded-reader",
                          "api": ["api-a", "api-b"], "executor": ["executor-a"],
                          "notifier": ["notifier-a"], "supervisor": ["supervisor-a"],
                          "actionWorkers": {"full": ["worker-a"]},
                          "sensorWorkers": {"default": ["sensor-a"]}},
}


def render(values, upgrade=True):
    args = ["helm", "template", "profile", str(CHART), "-f", "-"]
    if upgrade:
        args.append("--is-upgrade")
    return subprocess.run(
        args,
        input=yaml.safe_dump(values), capture_output=True, text=True, check=False,
    )


def workloads(result):
    assert result.returncode == 0, result.stderr
    return [doc for doc in yaml.safe_load_all(result.stdout) if doc]


class RecordedAdmissionTests(unittest.TestCase):
    def test_dedicated_db_and_reporter_secrets_preserve_pod_configuration(self):
        docs = workloads(render(PROFILE))
        roles = [doc for doc in docs if doc["kind"] == "StatefulSet"
                 and "attune.dev/recorded-slot" in doc["spec"]["selector"]["matchLabels"]]
        self.assertEqual(len(roles), 7)
        secrets = set()
        reporters = 0
        for doc in roles:
            spec = doc["spec"]
            pod = spec["template"]["spec"]
            main = pod["containers"][0]
            self.assertEqual(spec["replicas"], 1)
            self.assertEqual(spec["updateStrategy"]["type"], "OnDelete")
            env = {item["name"]: item for item in main["env"]}
            self.assertEqual(len(env), len(main["env"]))
            db = env["ATTUNE__DATABASE__URL"]["valueFrom"]["secretKeyRef"]["name"]
            secrets.add(db)
            self.assertNotIn("infrastructure", yaml.safe_dump(main))
            self.assertIn("recorded-postgres-ca", [mount["name"] for mount in main["volumeMounts"]])
            if "ATTUNE_RECORDED_CONSUMER_IDENTITY_FILE" in env:
                reporters += 1
                projection = next(v for v in pod["volumes"] if v["name"] == "recorded-projection")
                self.assertEqual(projection["secret"]["secretName"], db)
                self.assertEqual(projection["secret"]["items"], [{"key": "identity.json", "path": "identity.json"}])
                self.assertEqual(pod["initContainers"][-1]["securityContext"]["runAsUser"],
                                 main["securityContext"]["runAsUser"])
                self.assertIn("chmod 600", pod["initContainers"][-1]["args"][0])
                self.assertFalse(any(m["name"] == "recorded-projection" for m in main["volumeMounts"]))
            if main["name"] == "executor":
                self.assertEqual(pod["nodeSelector"]["kubernetes.io/hostname"], "executor-node")
            if main["name"] == "sensor":
                self.assertEqual(env["ATTUNE_API_URL"]["value"], "https://attune.example.invalid")
                self.assertEqual(env["ATTUNE_WORKLOAD_SANDBOX"]["value"], "bubblewrap")
                self.assertEqual(main["securityContext"]["seccompProfile"]["type"], "Localhost")
                self.assertEqual(main["securityContext"]["appArmorProfile"]["localhostProfile"], "test-app-armor")
                self.assertEqual(main["securityContext"]["procMount"], "Unmasked")
                self.assertIs(pod["hostUsers"], False)
        self.assertEqual(len(secrets), 7)
        self.assertEqual(reporters, 5)
        self.assertEqual({doc["metadata"]["labels"]["app.kubernetes.io/component"]
                          for doc in docs if doc["kind"] == "Job"}, {"init-packs", "content-ready", "recorded-ready"})

    def test_fresh_install_has_initial_user_and_blocking_readiness(self):
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["initialUserSecret"] = "initial-admin"
        docs = workloads(render(values, upgrade=False))
        jobs = {doc["metadata"]["labels"]["app.kubernetes.io/component"]: doc
                for doc in docs if doc["kind"] == "Job"}
        self.assertEqual(set(jobs), {"init-user", "init-packs", "content-ready", "recorded-ready"})
        init_user = jobs["init-user"]["spec"]["template"]["spec"]["containers"][0]
        env = {entry["name"]: entry for entry in init_user["env"]}
        self.assertEqual(env["PGSSLMODE"]["value"], "verify-full")
        self.assertEqual(env["DB_PASSWORD"]["valueFrom"]["secretKeyRef"]["name"], "initial-admin")
        self.assertEqual(jobs["init-packs"]["metadata"]["annotations"]["helm.sh/hook"], "post-install")
        readiness = jobs["recorded-ready"]
        self.assertEqual(readiness["metadata"]["annotations"]["helm.sh/hook-weight"], "20")
        spec = readiness["spec"]["template"]["spec"]
        self.assertFalse(spec["automountServiceAccountToken"])
        self.assertIn("sslmode=verify-full", spec["containers"][0]["args"][0])
        self.assertEqual(spec["volumes"][0]["secret"]["secretName"], "recorded-reader")

    def test_quiesced_leaves_only_infrastructure_running(self):
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["quiesced"] = True
        docs = workloads(render(values))
        replicas = {doc["spec"]["replicas"] for doc in docs if doc["kind"] == "StatefulSet"
                    and "attune.dev/recorded-slot" in doc["spec"]["selector"]["matchLabels"]}
        self.assertEqual(replicas, {0})
        self.assertFalse(any(doc["kind"] == "Job" for doc in docs))

    def test_duplicate_secret_and_missing_replica_fail(self):
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["executor"] = ["api-b"]
        self.assertIn("distinct existing Secret names", render(values).stderr)
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["api"] = ["api-a"]
        self.assertIn("one recordedAdmission Secret per configured replica", render(values).stderr)
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["generation"] = ""
        self.assertIn("must name the activated rollout", render(values, upgrade=False).stderr)
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["readinessSecret"] = ""
        self.assertIn("readinessSecret is required", render(values, upgrade=False).stderr)

    def test_bubblewrap_profiles_require_the_sandbox_and_node_placement(self):
        values = deepcopy(PROFILE)
        values["sensorWorkers"][0]["env"] = []
        self.assertIn("exactly one ATTUNE_WORKLOAD_SANDBOX=bubblewrap", render(values).stderr)
        values = deepcopy(PROFILE)
        del values["sensorWorkers"][0]["nodeSelector"]
        self.assertIn("bubblewrapProfiles requires workloadSecurity, a nodeSelector", render(values).stderr)

    def test_default_preserves_migrations_and_deployments(self):
        docs = workloads(render({"security": {"existingSecret": "legacy"}}))
        self.assertTrue(any(doc["kind"] == "Job" and doc["metadata"]["labels"].get(
            "app.kubernetes.io/component") == "migrations" for doc in docs))
        self.assertTrue(any(doc["kind"] == "Deployment" and doc["metadata"]["name"].endswith(
            "-executor") for doc in docs))


if __name__ == "__main__":
    unittest.main()
