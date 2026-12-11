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


def render(values, upgrade=True, release="profile"):
    args = ["helm", "template", release, str(CHART), "-f", "-"]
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
        self.assertIn("/opt/attune/recorded-readiness/recorded-ready.sh", spec["containers"][0]["args"][0])
        self.assertEqual(spec["volumes"][0]["secret"]["secretName"], "recorded-reader")

    def test_recorded_api_readiness_preserves_an_internal_bootstrap_path(self):
        values = deepcopy(PROFILE)
        values["api"]["service"] = {"port": 80}
        values["mcp"] = {"enabled": True}
        for upgrade in (False, True):
            docs = workloads(render(values, upgrade=upgrade))
            bootstrap_api, = [doc for doc in docs if doc["kind"] == "Service"
                              and doc["metadata"]["labels"].get("app.kubernetes.io/component") == "api-bootstrap"]
            self.assertTrue(bootstrap_api["spec"]["publishNotReadyAddresses"])
            public_api, = [doc for doc in docs if doc["kind"] == "Service"
                           and doc["metadata"]["name"] == "profile-attune-api"]
            self.assertFalse(public_api["spec"].get("publishNotReadyAddresses", False))
            policy, = [doc for doc in docs if doc["kind"] == "NetworkPolicy"
                       and doc["metadata"]["name"] == "profile-attune-recorded-api"]
            self.assertEqual(policy["spec"]["podSelector"]["matchLabels"][
                "app.kubernetes.io/component"], "api")
            allowed = [source["podSelector"]["matchLabels"]
                       for source in policy["spec"]["ingress"][0]["from"]]
            self.assertTrue(all(selector["app.kubernetes.io/instance"] == "profile"
                                for selector in allowed))
            bootstrap, = [selector for selector in allowed
                          if selector.get("attune.dev/bootstrap-api-client") == "true"]
            self.assertNotIn("app.kubernetes.io/component", bootstrap)
            self.assertEqual({selector.get("app.kubernetes.io/component") for selector in allowed
                              if "app.kubernetes.io/component" in selector}, {"web", "mcp"})
            for component in ("web", "mcp"):
                template, = [doc["spec"]["template"] for doc in docs if doc["kind"] == "Deployment"
                             and doc["spec"]["template"]["metadata"]["labels"].get(
                                 "app.kubernetes.io/component") == component]
                selector, = [item for item in allowed
                             if item.get("app.kubernetes.io/component") == component]
                self.assertTrue(all(template["metadata"]["labels"].get(key) == value
                                    for key, value in selector.items()))
            self.assertEqual(policy["spec"]["ingress"][0]["ports"], [
                {"protocol": "TCP", "port": "http"},
            ])
            for service in (bootstrap_api, public_api):
                self.assertEqual(service["spec"]["ports"][0]["port"], 80)
                self.assertEqual(service["spec"]["ports"][0]["targetPort"], "http")
            script, = [doc["data"]["recorded-ready.sh"] for doc in docs if doc["kind"] == "ConfigMap"
                       and "recorded-ready.sh" in doc["data"]]
            self.assertIn("sslmode=verify-full", script)
            self.assertIn("current_recorded_consumer_evidence", script)
            for doc in docs:
                if doc["kind"] != "StatefulSet":
                    continue
                pod = doc["spec"]["template"]["spec"]
                main = pod["containers"][0]
                if main["name"] == "api":
                    gate, = [container for container in pod["containers"] if container["name"] == "recorded-ready"]
                    self.assertEqual(gate["readinessProbe"]["exec"]["command"],
                                     ["/bin/sh", "/opt/attune/recorded-readiness/recorded-ready.sh"])
                    self.assertEqual(gate["readinessProbe"]["failureThreshold"], 1)
                    self.assertEqual(main["readinessProbe"]["httpGet"]["path"], "/health/ready")
                if main["name"] in ("executor", "worker"):
                    expected = f'http://{bootstrap_api["metadata"]["name"]}:80'
                    self.assertIn({"name": "ATTUNE_API_URL", "value": expected}, main["env"])
                    wait, = [container for container in pod["initContainers"]
                             if container["name"] == "wait-for-api-platform"]
                    self.assertIn(expected + "/health/ready", wait["args"][0])

            clients = set()
            for doc in docs:
                if doc["kind"] not in ("Deployment", "StatefulSet", "Job"):
                    continue
                labels = doc["spec"]["template"].get("metadata", {}).get("labels", {})
                if labels.get("attune.dev/bootstrap-api-client") == "true":
                    clients.add(labels["app.kubernetes.io/component"])
            self.assertEqual(clients, {
                "executor", "action-worker-full", "sensor-worker-default",
                "init-packs", "content-ready",
            })

    def test_long_release_names_get_distinct_recorded_readiness_configs(self):
        releases = ("r" * 52 + "a", "r" * 52 + "b")
        names = []
        for release in releases:
            docs = workloads(render(PROFILE, release=release))
            config, = [doc for doc in docs if doc["kind"] == "ConfigMap"
                       and "recorded-ready.sh" in doc.get("data", {})]
            name = config["metadata"]["name"]
            self.assertLessEqual(len(name), 63)
            names.append(name)
            for doc in docs:
                if doc["kind"] not in ("StatefulSet", "Job"):
                    continue
                for volume in doc["spec"]["template"]["spec"].get("volumes", []):
                    if volume["name"] == "recorded-readiness-check":
                        self.assertEqual(volume["configMap"]["name"], name)
        self.assertNotEqual(*names)

    def test_bootstrap_service_stays_with_an_existing_recorded_cohort(self):
        def bootstrap_service(docs):
            service, = [doc for doc in docs if doc["kind"] == "Service"
                        and doc["metadata"]["labels"].get("app.kubernetes.io/component") == "api-bootstrap"]
            return service

        def api_templates(docs):
            return [doc["spec"]["template"] for doc in docs if doc["kind"] == "StatefulSet"
                    and doc["spec"]["template"]["metadata"]["labels"].get("app.kubernetes.io/component") == "api"]

        values = deepcopy(PROFILE)
        installed = workloads(render(values, upgrade=False))
        values["web"] = {"ingress": {"enabled": True, "hosts": [
            {"host": "attune.example.invalid", "paths": [{"path": "/", "pathType": "Prefix"}]},
        ]}}
        ingress_upgrade = workloads(render(values))
        ingress, = [doc for doc in ingress_upgrade if doc["kind"] == "Ingress"]
        for rule in ingress["spec"]["rules"]:
            for path in rule["http"]["paths"]:
                self.assertEqual(path["backend"]["service"]["name"], "profile-attune-web")
        original = bootstrap_service(installed)
        self.assertEqual(bootstrap_service(ingress_upgrade), original)
        self.assertEqual(api_templates(ingress_upgrade), api_templates(installed))
        self.assertEqual(original["spec"]["selector"]["attune.dev/recorded-generation"],
                         values["recordedAdmission"]["generation"])
        for template in api_templates(installed):
            self.assertNotIn("attune.dev/release-revision", template["metadata"]["labels"])
            self.assertNotIn("attune.dev/release-revision", template["metadata"]["annotations"])
            self.assertTrue(all(template["metadata"]["labels"].get(key) == value
                                for key, value in original["spec"]["selector"].items()))
        for doc in ingress_upgrade:
            if doc["kind"] == "Job" and doc["metadata"]["labels"].get("app.kubernetes.io/component") in (
                "init-packs", "content-ready",
            ):
                env = doc["spec"]["template"]["spec"]["containers"][0]["env"]
                self.assertIn({"name": "ATTUNE_API_URL", "value": f'http://{original["metadata"]["name"]}:8080'}, env)

        values["recordedAdmission"]["generation"] = "3ec5369d-ce51-4c27-84cc-ceb5f301fd39"
        replacement = bootstrap_service(workloads(render(values)))
        self.assertNotEqual(replacement["metadata"]["name"], original["metadata"]["name"])
        self.assertEqual(replacement["spec"]["selector"]["attune.dev/recorded-generation"],
                         values["recordedAdmission"]["generation"])
        self.assertTrue(all(any(template["metadata"]["labels"].get(key) != value
                                for key, value in replacement["spec"]["selector"].items())
                            for template in api_templates(installed)))

    def test_quiesced_leaves_only_infrastructure_running(self):
        values = deepcopy(PROFILE)
        values["recordedAdmission"]["quiesced"] = True
        docs = workloads(render(values))
        replicas = {doc["spec"]["replicas"] for doc in docs if doc["kind"] == "StatefulSet"
                    and "attune.dev/recorded-slot" in doc["spec"]["selector"]["matchLabels"]}
        self.assertEqual(replicas, {0})
        self.assertFalse(any(doc["kind"] == "Job" for doc in docs))

    def test_mcp_pauses_with_the_recorded_api(self):
        values = deepcopy(PROFILE)
        values["mcp"] = {"enabled": True, "replicaCount": 2}
        for quiesced, expected in ((True, 0), (False, 2)):
            values["recordedAdmission"]["quiesced"] = quiesced
            for upgrade in (False, True):
                with self.subTest(quiesced=quiesced, upgrade=upgrade):
                    mcp, = [doc for doc in workloads(render(values, upgrade=upgrade))
                            if doc["kind"] == "Deployment" and doc["metadata"]["name"].endswith("-mcp")]
                    self.assertEqual(mcp["spec"]["replicas"], expected)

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

    def test_missing_recorded_profile_behaves_as_disabled_for_reused_values(self):
        docs = workloads(render({
            "security": {"existingSecret": "legacy"},
            "recordedAdmission": None,
        }))
        self.assertFalse(any(doc["kind"] == "StatefulSet" and
                             doc["spec"]["template"]["metadata"]["labels"].get(
                                 "attune.dev/recorded-profile") == "true" for doc in docs))
        self.assertFalse(any(doc["kind"] == "Service" and
                             doc["metadata"]["labels"].get(
                                 "app.kubernetes.io/component") == "api-bootstrap" for doc in docs))
        self.assertFalse(any(doc["kind"] == "NetworkPolicy" and
                             doc["metadata"]["name"].endswith("-recorded-api") for doc in docs))
        self.assertTrue(any(doc["kind"] == "Job" and doc["metadata"]["labels"].get(
            "app.kubernetes.io/component") == "migrations" for doc in docs))
        self.assertTrue(any(doc["kind"] == "Deployment" and doc["metadata"]["name"].endswith(
            "-executor") for doc in docs))


if __name__ == "__main__":
    unittest.main()
