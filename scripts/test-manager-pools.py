#!/usr/bin/env python3
"""Check the boundaries between the two manager pool modes in rendered Helm."""

import copy
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

CHART = Path(__file__).resolve().parent.parent / 'charts' / 'attune'
FIXTURE = yaml.safe_load((CHART / 'ci' / 'manager-database-values.yaml').read_text())
DATABASE_ENV = {
    'ATTUNE_MANAGER_POD_TOKEN_FILE',
    'ATTUNE_MANAGER_POSTGRES_URL',
    'ATTUNE_MANAGER_POSTGRES_SCHEMA',
    'ATTUNE_MANAGER_POSTGRES_READY_FILE',
}
PLATFORM_ENV = {
    'ATTUNE__DATABASE__URL',
    'ATTUNE__MESSAGE_QUEUE__URL',
    'ATTUNE__SECURITY__JWT_SECRET',
    'ATTUNE__SECURITY__ENCRYPTION_KEY',
}


def template(values):
    with tempfile.TemporaryDirectory(prefix='attune-manager-pools-') as directory:
        path = Path(directory) / 'values.yaml'
        path.write_text(yaml.safe_dump(values))
        return subprocess.run(
            ['helm', 'template', 'manager-test', str(CHART), '--namespace', 'manager-test', '-f', str(path)],
            capture_output=True,
            text=True,
        )


def pools(documents):
    return {
        pool['metadata']['name'].split('-', 1)[0]: pool
        for pool in documents
        if pool['kind'] == 'StatefulSet'
        and 'attune.dev/manager-pool' in pool['spec']['selector']['matchLabels']
    }


class ManagerPoolTests(unittest.TestCase):
    def render(self, values):
        rendered = template(values)
        self.assertEqual(rendered.returncode, 0, rendered.stderr)
        return [document for document in yaml.safe_load_all(rendered.stdout) if document]

    def render_failure(self, values, message):
        rendered = template(values)
        self.assertNotEqual(rendered.returncode, 0)
        self.assertIn(message, rendered.stderr)

    def config(self, documents):
        return yaml.safe_load(next(d['data']['config.yaml'] for d in documents
                                   if d['kind'] == 'ConfigMap' and 'config.yaml' in d['data']))

    def assert_pool_mode(self, pool, mode):
        pod = pool['spec']['template']['spec']
        self.assertFalse(pod['automountServiceAccountToken'])
        manager = pod['containers'][0]
        self.assertEqual(manager['command'][-1], '--api-manager')
        env = {entry['name']: entry.get('value') for entry in manager['env']}
        self.assertEqual(env['ATTUNE_WORKLOAD_SANDBOX'], 'bubblewrap')
        for container in [manager, *pod['initContainers']]:
            self.assertFalse(PLATFORM_ENV.intersection(entry['name'] for entry in container.get('env', [])))
        volumes = {volume['name']: volume for volume in pod['volumes']}
        declared_mode = mode == 'managedPostgres'
        self.assertEqual(set(env).intersection(DATABASE_ENV), DATABASE_ENV if declared_mode else set())
        self.assertEqual('identity' in volumes, declared_mode)
        self.assertEqual('manager-postgres-ca' in volumes, declared_mode)
        self.assertEqual('status' in volumes, declared_mode)
        self.assertEqual('readinessProbe' in manager, declared_mode)
        if declared_mode:
            self.assertEqual(manager['readinessProbe']['exec']['command'][-1], '--check-database-ready')
        return volumes

    def test_api_only_defaults_without_database_provisioning(self):
        values = copy.deepcopy(FIXTURE)
        del values['managerDatabase']
        del values['database']
        del values['managerPools']['pools'][1]['mode']
        documents = self.render(values)
        config = self.config(documents)
        self.assertEqual(len(config['manager_enrollments']), 2)
        self.assertNotIn('manager_kubernetes_database', config)
        self.assertNotIn('maintenance', config)
        self.assertFalse(any(d['kind'] == 'ClusterRole' for d in documents))
        self.assertFalse(any(d['kind'] == 'Job' and 'manager-db' in d['metadata']['name'] for d in documents))
        manager_pools = pools(documents)
        self.assertEqual(set(manager_pools), {'action', 'sensor'})
        for pool in manager_pools.values():
            self.assert_pool_mode(pool, 'apiOnly')

    def test_mixed_mode_scopes_database_inventory_egress_and_log_custody(self):
        documents = self.render(FIXTURE)
        action, sensor = (pools(documents)[role] for role in ('action', 'sensor'))
        action_volumes = self.assert_pool_mode(action, 'apiOnly')
        sensor_volumes = self.assert_pool_mode(sensor, 'managedPostgres')
        config = self.config(documents)
        self.assertEqual(len(config['manager_enrollments']), 2)
        database_pools = config['manager_kubernetes_database']['pools']
        self.assertEqual(database_pools, [{'role': 'sensor', 'pool': 'observe',
                                          'service_account': sensor['metadata']['name']}])
        identity = sensor_volumes['identity']['projected']['sources'][0]['serviceAccountToken']
        self.assertEqual(identity['audience'], config['manager_kubernetes_database']['audience'])
        self.assertEqual(action['spec']['volumeClaimTemplates'][0]['spec']['accessModes'], ['ReadWriteOnce'])
        self.assertNotIn('volumeClaimTemplates', sensor['spec'])
        self.assertEqual([x['key'] for x in action_volumes['enrollment']['secret']['items']], ['key', 'log-key'])
        self.assertEqual([x['key'] for x in sensor_volumes['enrollment']['secret']['items']], ['key'])
        policy_ports = {
            d['spec']['podSelector']['matchLabels']['attune.dev/manager-pool']: sorted(
                port['port'] for rule in d['spec']['egress'] for port in rule['ports'])
            for d in documents if d['kind'] == 'NetworkPolicy'
        }
        self.assertEqual(policy_ports[action['metadata']['name']], [443])
        self.assertEqual(policy_ports[sensor['metadata']['name']], [443, 5432])

    def test_provisioning_uses_verified_tls_for_each_database_connection(self):
        documents = self.render(FIXTURE)
        job = next(d for d in documents if d['kind'] == 'Job' and 'manager-db' in d['metadata']['name'])
        provisioner = job['spec']['template']['spec']['containers'][0]
        script = provisioner['args'][0]
        subprocess.run(['sh', '-n'], input=script, text=True, check=True)
        with tempfile.TemporaryDirectory(prefix='attune-test-psql-') as directory:
            psql = Path(directory) / 'psql'
            psql.write_text("#!/bin/sh\nprintf '%s\\n' \"$1\" \"$2\" >> \"$PSQL_CALLS\"\nprintf 't\\n'\n")
            psql.chmod(0o755)
            log = Path(directory) / 'calls'
            subprocess.run(
                ['env', f'PATH={directory}:/usr/bin:/bin', f'PSQL_CALLS={log}', 'sh', '-ec', script],
                check=True,
                capture_output=True,
                text=True,
                timeout=5,
            )
            conninfo = '--dbname=service=attune-manager-provision sslmode=verify-full gssencmode=disable'
            self.assertEqual(log.read_text().splitlines(), ['-X', conninfo] * 4)

    def test_managed_postgres_rotation_uses_database_budget(self):
        values = copy.deepcopy(FIXTURE)
        values['managerPools']['pools'][0]['mode'] = 'managedPostgres'
        self.render_failure(values, 'maxConnections must be at least 106')
        values['database']['postgresql']['maxConnections'] = 106
        for pool in pools(self.render(values)).values():
            self.assert_pool_mode(pool, 'managedPostgres')

    def test_object_mode_supports_per_pod_rwo_cache(self):
        values = copy.deepcopy(FIXTURE)
        values['storage'] = {
            'mode': 'object',
            'object': {'bucket': 'fixture-cache', 'region': 'us-east-1'},
            'local': {'mode': 'genericEphemeralVolume'},
        }
        for pool in pools(self.render(values)).values():
            volumes = pool['spec']['template']['spec']['volumes']
            by_name = {volume['name']: volume for volume in volumes}
            for cache in ('packs', 'runtime-envs'):
                self.assertEqual(by_name[cache]['ephemeral']['volumeClaimTemplate']['spec']['accessModes'],
                                 ['ReadWriteOnce'])

    def test_rejects_invalid_mode_and_override_of_manager_credentials(self):
        values = copy.deepcopy(FIXTURE)
        values['managerPools']['pools'][0]['mode'] = 'direct'
        self.render_failure(values, 'mode')
        values['managerPools']['pools'][0]['mode'] = 'apiOnly'
        for name in ('ATTUNE_MANAGER_POD_TOKEN_FILE', 'ATTUNE__DATABASE__URL', 'ATTUNE_WORKLOAD_SANDBOX'):
            values['managerPools']['pools'][0]['env'] = [{'name': name, 'value': 'fixture'}]
            self.render_failure(values, f'reserved variable {name}')

    def test_rejects_reused_enrollment_and_unsafe_database_url(self):
        values = copy.deepcopy(FIXTURE)
        values['managerPools']['pools'][0]['enrollmentSecret'] = values['managerPools']['pools'][1]['enrollmentSecret']
        self.render_failure(values, 'distinct enrollment Secrets')
        values = copy.deepcopy(FIXTURE)
        values['managerDatabase']['postgresUrl'] = 'postgresql://db.example.test/attune?sslmode=require'
        self.render_failure(values, 'sslmode=verify-full')


if __name__ == '__main__':
    unittest.main()
