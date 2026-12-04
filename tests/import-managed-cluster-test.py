#!/usr/bin/env python3
"""Run the import script with isolated kubectl/clusteradm stubs, never a cluster."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'docs/acm/cluster-onboarding/import-managed-cluster.sh'
CRDS = 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: klusterlets.operator.open-cluster-management.io\n'
MANIFEST = '''apiVersion: apps/v1
kind: Deployment
metadata:
  name: klusterlet
  namespace: open-cluster-management-agent
---
apiVersion: v1
kind: Secret
metadata:
  name: bootstrap-hub-kubeconfig
  namespace: open-cluster-management-agent
stringData:
  kubeconfig: SYNTHETIC-IMPORT-CREDENTIAL
'''

# Every invocation is logged. Unknown calls fail; PATH contains only these
# stubs and the local utilities the script needs, so there is no live fallback.
STUB = r'''
import base64, json, os, pathlib, sys
root = pathlib.Path(os.environ['IMPORT_TEST_DIR'])
state = json.loads((root / 'state.json').read_text())
config = state['config']
tool = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
payload = sys.stdin.read() if '-f' in args and args[args.index('-f') + 1] == '-' else ''
call = {'tool': tool, 'args': args[:], 'input': payload}
with (root / 'calls.jsonl').open('a') as stream:
    stream.write(json.dumps(call) + '\n')

def done(value='', code=0):
    (root / 'state.json').write_text(json.dumps(state))
    print(value, end='')
    sys.exit(code)

def flag(name):
    if name in args:
        index = args.index(name)
        value = args[index + 1]
        del args[index:index + 2]
        return value

if tool == 'sleep':
    done()
context = flag('--context')
flag('--request-timeout')
args = [a for a in args if not a.startswith('--request-timeout=')]
namespace = flag('-n') or flag('--namespace')
if tool == 'clusteradm':
    if 'join' in args:
        state['exists'] = True
    elif 'accept' in args:
        state['accepted'] = True
    elif args[:2] == ['get', 'token']:
        done(json.dumps({'hub-token': 'SYNTHETIC-JOIN-TOKEN'}))
    else:
        done('unexpected clusteradm command', 90)
    done()
if args[:2] == ['config', 'get-contexts']:
    done('control\ntarget\n')
if args[:2] == ['config', 'current-context']:
    done('control')
if args[:2] == ['config', 'view']:
    done('https://api.hub.example.test:6443')
if args[:2] == ['get', 'crd']:
    if config.get('discovery_error'):
        done('forbidden', 1)
    done('customresourcedefinition/multiclusterengines.multicluster.openshift.io' if config.get('acm', True) else '')
if args[:2] == ['get', 'serviceaccount']:
    done('serviceaccount/agent-registration-bootstrap', 0 if namespace == config.get('sa_namespace', 'open-cluster-management') else 1)
if args[:2] == ['get', 'managedcluster']:
    if config.get('cluster_read_error'):
        done('forbidden', 1)
    if not state.get('exists'):
        done('', 0 if '--ignore-not-found' in args else 1)
    if '-o' in args and args[args.index('-o') + 1] == 'json':
        done(json.dumps({'spec': {'hubAcceptsClient': state.get('accepted', False)},
                         'status': {'conditions': [{'type': 'ManagedClusterJoined',
                            'status': 'True' if config.get('joined') else 'False'}]}}))
    done('true' if state.get('accepted') else 'false')
if args[:2] == ['get', 'secret']:
    if namespace == 'openshift-gitops':
        done('secret/test-cluster-application-manager-cluster-secret')
    if config.get('secret_error'):
        done('forbidden', 1)
    state['polls'] = state.get('polls', 0) + 1
    if config.get('missing_secret') or state['polls'] < config.get('ready_at', 1):
        done()
    data = {key: base64.b64encode(state[key].encode()).decode()
            for key in ('crds.yaml', 'import.yaml')}
    if config.get('partial_secret'):
        del data['import.yaml']
    if config.get('empty_key'):
        data[config['empty_key']] = ''
    if config.get('invalid_key'):
        data[config['invalid_key']] = '!'
    done(json.dumps({'data': data}))
if args[:2] == ['create', 'token']:
    done('SYNTHETIC-JOIN-TOKEN')
if args[:2] == ['patch', 'managedcluster']:
    state['accepted'] = True
    done()
if args[0] == 'apply':
    if context == 'control':
        if 'kind: ManagedCluster\n' in payload:
            state['exists'] = state['accepted'] = True
        elif 'kind: ManagedClusterAddOn\n' not in payload:
            done('unexpected hub apply', 90)
    elif context == 'target' and payload == state['crds.yaml']:
        if config.get('crd_apply_error'):
            done('CRD apply denied', 1)
        state['crds_applied'] = True
    elif context == 'target' and payload == state['import.yaml']:
        if not state.get('established'):
            done('CRDs not established', 90)
        if config.get('import_apply_error'):
            sys.stderr.write('SYNTHETIC-IMPORT-CREDENTIAL')
            done('', 1)
    else:
        done('unexpected spoke payload', 90)
    done()
if args[0] == 'wait':
    if '--for=condition=Established' in args:
        if not state.get('crds_applied') or payload != state['crds.yaml']:
            done('wait before CRD apply', 90)
        if config.get('crd_wait_error'):
            done('CRD not established', 1)
        state['established'] = True
    if '--for=condition=ManagedClusterJoined' in args and config.get('join_wait_error'):
        done('not joined', 1)
    done()
done('unexpected command: ' + str(call), 90)
'''


class ImportTests(unittest.TestCase):
    def run_import(self, *, confirmed=True, clusteradm=True, flags=(), **config):
        with tempfile.TemporaryDirectory(prefix='import-managed-cluster-test-') as directory:
            root = Path(directory)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            for name in ('bash', 'cat', 'grep', 'seq', 'jq'):
                source = shutil.which(name)
                self.assertIsNotNone(source, f'{name} is required for local tests')
                (bin_dir / name).symlink_to(source)
            for name in ('kubectl', 'sleep') + (('clusteradm',) if clusteradm else ()):
                executable = bin_dir / name
                executable.write_text(f'#!{sys.executable}\n' + STUB)
                executable.chmod(0o700)
            state = {'config': config, 'exists': config.get('exists', False),
                     'accepted': config.get('accepted', False),
                     'crds.yaml': CRDS, 'import.yaml': MANIFEST}
            (root / 'state.json').write_text(json.dumps(state))
            # Do not inherit the operator's real kubeconfig, shell startup files,
            # credential variables, or onboarding defaults.
            env = {'PATH': str(bin_dir), 'IMPORT_TEST_DIR': str(root),
                   'HOME': str(root), 'KUBECONFIG': str(root / 'unused-kubeconfig')}
            args = [str(bin_dir / 'bash'), str(SCRIPT), '--hub-context', 'control',
                    '--spoke-context', 'target', '--cluster-name', 'test-cluster', *flags]
            if confirmed:
                args.append('--yes')
            result = subprocess.run(args, env=env, text=True, capture_output=True, timeout=30)
            calls = [json.loads(line) for line in (root / 'calls.jsonl').read_text().splitlines()]
        self.assertNotIn('SYNTHETIC-IMPORT-CREDENTIAL', result.stdout + result.stderr)
        self.assertNotIn('SYNTHETIC-JOIN-TOKEN', result.stdout + result.stderr)
        return result, calls

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @staticmethod
    def writes(calls):
        return [c for c in calls if c['tool'] == 'clusteradm' or
                any(verb in c['args'] for verb in ('apply', 'patch', 'create', 'delete'))]

    @staticmethod
    def spoke_applies(calls):
        return [c for c in calls if c['args'][:2] == ['--context', 'target'] and 'apply' in c['args']]

    def test_acm_uses_hub_bundle_without_clusteradm(self):
        result, calls = self.run_import(clusteradm=False)
        self.assert_success(result)
        self.assertIn('Import method:    acm', result.stdout)
        self.assertEqual([c['input'] for c in self.spoke_applies(calls)], [CRDS, MANIFEST])
        self.assertFalse(any(c['tool'] == 'clusteradm' or 'token' in c['args'] for c in calls))
        hub_apply = next(c['input'] for c in calls if 'kind: ManagedCluster\n' in c['input'])
        self.assertIn('hubAcceptsClient: true', hub_apply)
        # ACM's import controller owns the cluster namespace. It deletes a
        # namespace labelled cluster.open-cluster-management.io/managedCluster
        # that has no ManagedCluster yet, so creating one here loses a race we
        # cannot win: the import Secret never arrives, or the admission webhook
        # refuses the ManagedCluster over a terminating namespace.
        self.assertNotIn('kind: Namespace', hub_apply)
        self.assertNotIn('cluster.open-cluster-management.io/managedCluster', hub_apply)
        self.assertFalse(any('kind: Namespace' in c['input'] for c in calls))
        for c in calls:
            self.assertNotIn('SYNTHETIC-IMPORT-CREDENTIAL', ' '.join(c['args']))
        self.assertTrue(any('kind: ManagedClusterAddOn\n' in c['input'] for c in calls))
        self.assertTrue(any('openshift-gitops' in c['args'] for c in calls))

    def test_preview_never_mutates_or_reads_credentials(self):
        for acm in (True, False):
            with self.subTest(acm=acm):
                result, calls = self.run_import(confirmed=False, acm=acm)
                self.assert_success(result)
                self.assertFalse(self.writes(calls))
                self.assertFalse(any('secret' in c['args'] for c in calls))

    def test_failed_detection_and_cluster_read_never_fall_back(self):
        for failure in ('discovery_error', 'cluster_read_error'):
            with self.subTest(failure=failure):
                result, calls = self.run_import(**{failure: True})
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.writes(calls))

    def test_acm_rejects_upstream_only_options(self):
        for flags in (['--use-bootstrap-token'], ['--force-internal-endpoint-lookup'],
                      ['--registration-sa-namespace', 'custom-registration']):
            with self.subTest(flags=flags):
                result, calls = self.run_import(flags=flags)
                self.assertEqual(result.returncode, 2)
                self.assertFalse(self.writes(calls))

    def test_joined_clusters_are_not_reinstalled(self):
        for acm in (True, False):
            with self.subTest(acm=acm):
                result, calls = self.run_import(acm=acm, exists=True, accepted=True, joined=True)
                self.assert_success(result)
                self.assertFalse(self.spoke_applies(calls))
                self.assertFalse(any(c['tool'] == 'clusteradm' or 'token' in c['args'] or
                                     'patch' in c['args'] for c in calls))
                self.assertFalse(any('kind: ManagedCluster\n' in c['input'] for c in calls))

    def test_pending_acm_import_resumes_and_accepts_only_if_needed(self):
        for accepted in (True, False):
            with self.subTest(accepted=accepted):
                result, calls = self.run_import(exists=True, accepted=accepted)
                self.assert_success(result)
                patches = [c for c in calls if 'patch' in c['args']]
                self.assertEqual(len(patches), 0 if accepted else 1)
                if patches:
                    self.assertIn('{"spec":{"hubAcceptsClient":true}}', patches[0]['args'])
                self.assertEqual(len(self.spoke_applies(calls)), 2)
                self.assertFalse(any('kind: ManagedCluster\n' in c['input'] for c in calls))

    def test_delayed_bundle_and_final_poll_are_supported(self):
        for ready_at in (3, 60):
            with self.subTest(ready_at=ready_at):
                result, calls = self.run_import(ready_at=ready_at)
                self.assert_success(result)
                self.assertEqual(len(self.spoke_applies(calls)), 2)

    def test_missing_incomplete_and_unreadable_bundles_do_not_bootstrap(self):
        for failure in ('missing_secret', 'partial_secret', 'secret_error'):
            with self.subTest(failure=failure):
                result, calls = self.run_import(**{failure: True})
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.spoke_applies(calls))
                self.assertFalse(any(c['tool'] == 'clusteradm' for c in calls))

    def test_both_entries_must_decode_before_touching_spoke(self):
        for key in ('crds.yaml', 'import.yaml'):
            with self.subTest(key=key):
                result, calls = self.run_import(invalid_key=key)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.spoke_applies(calls))

    def test_empty_bundle_entries_do_not_bootstrap(self):
        for key in ('crds.yaml', 'import.yaml'):
            with self.subTest(key=key):
                result, calls = self.run_import(empty_key=key)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.spoke_applies(calls))

    def test_failed_crd_apply_or_wait_blocks_import_manifest(self):
        for failure in ('crd_apply_error', 'crd_wait_error'):
            with self.subTest(failure=failure):
                result, calls = self.run_import(**{failure: True})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual([c['input'] for c in self.spoke_applies(calls)], [CRDS])
                self.assertFalse(any('kind: ManagedClusterAddOn\n' in c['input'] for c in calls))

    def test_failed_import_does_not_log_credentials_or_continue(self):
        result, calls = self.run_import(import_apply_error=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('failed to apply ACM import resources', result.stderr)
        self.assertFalse(any('kind: ManagedClusterAddOn\n' in c['input'] for c in calls))

    def test_join_failure_blocks_addon_enablement(self):
        result, calls = self.run_import(join_wait_error=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any('kind: ManagedClusterAddOn\n' in c['input'] for c in calls))

    def test_upstream_ocm_retains_join_and_accept(self):
        for config, flags in (({}, []), ({'sa_namespace': 'absent'}, []),
                              ({}, ['--use-bootstrap-token']),
                              ({'sa_namespace': 'custom-registration'},
                               ['--registration-sa-namespace', 'custom-registration',
                                '--force-internal-endpoint-lookup'])):
            with self.subTest(config=config, flags=flags):
                result, calls = self.run_import(acm=False, flags=flags, **config)
                self.assert_success(result)
                joins = [c for c in calls if c['tool'] == 'clusteradm' and 'join' in c['args']]
                self.assertEqual(len(joins), 1)
                self.assertIn('SYNTHETIC-JOIN-TOKEN', joins[0]['args'])
                self.assertEqual('--force-internal-endpoint-lookup' in joins[0]['args'],
                                 '--force-internal-endpoint-lookup' in flags)
                self.assertTrue(any(c['tool'] == 'clusteradm' and 'accept' in c['args'] for c in calls))
                self.assertFalse(self.spoke_applies(calls))

    def test_upstream_ocm_still_requires_clusteradm(self):
        result, calls = self.run_import(acm=False, clusteradm=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('required command not found for upstream OCM: clusteradm', result.stderr)
        self.assertFalse(self.writes(calls))


if __name__ == '__main__':
    unittest.main(verbosity=2)
