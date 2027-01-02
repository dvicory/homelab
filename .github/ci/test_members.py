"""Run with python3 .github/ci/test_members.py."""
import unittest

from members import observe, X86

DRV = '0' * 32 + '-example.drv'
ART = {'drvPath': '/nix/store/' + DRV}
CHECK = dict(role='build', system=X86, group='checks', check='fast')
RECEIPT = CHECK | dict(checks=[dict(name='fast', **ART)], build=[ART])
GROUP = 'ci-receipt-x86_64-linux-checks-group-42'
PLAN = 'required-check-inventory-42'


def history(files, jobs=None, event='pull_request', attempt=1):
    return observe(dict(id=42, event=event, run_attempt=attempt), files,
                   lambda archive, name: archive.get(name), jobs)


class Members(unittest.TestCase):
    def test_receipt_cap_is_visible_and_output_categories_are_open(self):
        files = {f'ci-receipt-x86_64-linux-kind{i}-group-42': i for i in range(49)}
        coverage = {}

        def read(i, filename):
            row = dict(role='build', system=X86, group=f'kind{i}', check='tool', build=[ART])
            return dict(receipts=[row, row | dict(check='invalid', reusedFrom=10**5000)])

        rows = observe(dict(id=42), files, read, coverage=coverage)
        self.assertTrue(coverage['membersTruncated'])
        self.assertEqual([r['group'] for r in rows], [f'kind{i}' for i in range(48)])

    def test_partial_group_and_legacy(self):
        output = dict(role='build', system=X86, group='packages', check='client', build=[ART],
                      reusedFrom='123', attempt=5)
        rows = [output, RECEIPT | dict(check=''), None, RECEIPT | dict(attempt=True),
                output | dict(reusedFrom=True), output | dict(check='../secret'),
                output | dict(check='other', build=[{'drvPath': '/tmp/' + DRV}])]
        files = {GROUP: {'groups.json': dict(receipts=rows)},
                 PLAN: {'check-inventory.json': {X86: dict(verificationOwners={'fast': ['hosts.builder']},
                                                          verificationRequirements={'fast': 'portable'})}}}
        self.assertEqual(history(files), [
            dict(system=X86, group='packages', name='client', drv=DRV, resolution='reused', reusedFrom='123'),
            dict(system=X86, group='checks', name='fast', drv=DRV, resolution='unknown',
                 owners=['hosts.builder'], obligation='portable')])

    def test_failed_attempt_does_not_erase_retry(self):
        files = {'ci-failure-build-0-42-1': {'failed.json': [CHECK | dict(artifact=ART)]},
                 GROUP: {'groups.json': dict(receipts=[RECEIPT | dict(attempt=2)])}}
        rows = history(files, event='schedule', attempt=2)
        self.assertEqual([(r['resolution'], r['attempt'], r['missReason']) for r in rows],
                         [('failed', 1, 'independent'), ('executed', 2, 'independent')])

    def test_failed_package_in_a_mixed_batch(self):
        client = dict(role='build', system='aarch64-darwin', group='packages', check='client')
        files = {'ci-failure-packages-aarch64-darwin-42-1': {'failed.json': [client | dict(artifact=ART)]},
                 'ci-receipt-aarch64-darwin-development-group-42': {'groups.json': {'receipts': [
                     client | dict(group='devShells', check='default', build=[ART], attempt=1)]}}}
        self.assertEqual({r['name']: r['resolution'] for r in history(files, event='push')},
                         {'client': 'failed', 'default': 'executed'})

    def test_runtime_planning_is_not_execution(self):
        entries = [dict(name='blocked', artifact=ART, fresh=True), dict(name='queued', artifact=ART),
                   dict(name='hit', artifact=ART, build=[ART]), dict(name='ran', artifact=ART)]
        files = {'runtime-plan-42': {'runtime-plan.json': dict(checks=entries)},
                 'ci-metrics-failure-execute-0-1-42-1': {'failed.json': [
                     CHECK | dict(group='runtime', check='blocked', artifact=ART)]},
                 'ci-receipt-aarch64-linux-runtime-arm-42': {'groups.json': {'receipts': [
                     RECEIPT | dict(system='aarch64-linux', group='runtime', check='arm',
                                    checks=[dict(name='arm', **ART)])]}}}
        jobs = [dict(id=7, name=f'runtime (2) / ran ({X86})', run_attempt=1, conclusion='failure')]
        rows = {r['name']: r for r in history(files, jobs)}
        self.assertEqual({n: r['resolution'] for n, r in rows.items()},
                         dict(blocked='failed', queued='planned', hit='substituted', ran='dispatched', arm='executed'))
        self.assertEqual(rows['blocked']['missReason'], 'fresh-after-failure')
        self.assertEqual(rows['hit']['missReason'], 'signed-substitution')
        self.assertEqual(rows['ran']['jobId'], 7)
        old = dict(drvPath='/nix/store/' + '1' + DRV[1:])
        proof = dict(role='build', group='runtime', system=X86, check='ran', build=[old])
        files['ci-base-2'] = {'evidence.json': [dict(run='77', builds=[proof], results={})]}
        retry = jobs[0] | dict(id=8, run_attempt=2)
        for workers, expected in [(jobs, 'planned'), (jobs + [retry], 'dispatched'),
                                  ([retry, retry | dict(id=9)], 'planned')]:
            row = next(r for r in history(files, workers, attempt=2) if r['name'] == 'ran')
            self.assertEqual(row['resolution'], expected)
            if expected == 'dispatched':
                self.assertEqual((row['jobId'], row['attempt']), (8, 2))
                self.assertEqual(row['missReason'], 'changed-identity')
            else:
                self.assertNotIn('jobId', row)

    def test_rewind_worker_is_not_a_second_qemu_dispatch(self):
        alt = dict(drvPath='/nix/store/' + '1' + DRV[1:])
        entry = dict(name='vm', artifact=ART, alternatives={'amd': alt})
        files = {'runtime-batch-42-0': {'batch.json': [entry]}}
        worker = dict(id=9, name=f'runtime (0) / vm ({X86})', run_attempt=1)
        declaration = CHECK | dict(group='runtime', check='vm')
        receipt = declaration | dict(build=[alt], checks=[dict(name='vm', **alt)], attempt=1)
        success = {'groups.json': dict(receipts=[receipt])}
        failure = {'failed.json': [declaration | dict(artifact=alt)]}
        for archive, payload, outcome in [('ci-receipt-x86_64-linux-runtime-vm-42', success, 'executed'),
                                          ('ci-metrics-failure-execute-0-0-42-1', failure, 'failed')]:
            row, = history(files | {archive: payload}, [worker])
            self.assertEqual((row['resolution'], row['drv'], row['jobId']), (outcome, alt['drvPath'][11:], 9))
        receipt['attempt'] = 2
        self.assertEqual(history({'ci-receipt-x86_64-linux-runtime-vm-42': success}, [worker]), [])

    def test_carried_selection_is_not_a_fallback_for_a_fresh_plan(self):
        old = dict(drvPath='/nix/store/' + '1' + DRV[1:])
        files = {'ci-base-1': {'evidence.json': [dict(run='77', builds=[CHECK | dict(build=[old])], results={})]},
                 'ci-metrics-failure-linux-0-42-2': {'failed.json': [CHECK | dict(artifact=ART)]}}
        plan = dict(name='Discover platforms and trusted main executions', run_attempt=1)
        self.assertEqual(history(files, [plan], attempt=2)[0]['missReason'], 'changed-identity')
        self.assertEqual(history(files, [plan, plan | dict(run_attempt=2)], attempt=2)[0]['missReason'], 'unknown')

    def test_missing_evidence_is_not_a_miss_explanation(self):
        files = {GROUP: {'groups.json': dict(receipts=[RECEIPT])}}
        self.assertEqual(history(files)[0]['missReason'], 'unknown')
        proof = dict(builds=[], results={}, run='77')
        files['ci-base-1'] = {'evidence.json': [proof]}
        self.assertEqual(history(files)[0]['missReason'], 'missing-proof')
        proof['builds'].append(RECEIPT | dict(build=[dict(drvPath='/nix/store/' + '1' + DRV[1:])]))
        self.assertEqual(history(files)[0]['missReason'], 'changed-identity')
        proof['builds'].append(None)
        self.assertEqual(history(files)[0]['missReason'], 'unknown')

    def test_native_runner_mismatch_requires_inventory_fingerprint(self):
        app = dict(name='acceptance', system=X86)
        runner = dict(os='linux', image='old', kernel='6', docker='27')
        prior = dict(application=app, runner=runner, artifact=ART)
        platform = dict(nativeApplications=[app], nativeArtifacts={'acceptance': ART})
        receipt = dict(role='native', group='acceptance', check='', system=X86, build=[ART])
        files = {PLAN: {'check-inventory.json': {X86: platform}},
                 'ci-base-1': {'evidence.json': [dict(run='23', builds=[], results={'acceptance': prior})]},
                 'ci-receipt-native-x86_64-linux-acceptance-42': {'groups.json': dict(receipts=[receipt])}}
        self.assertEqual(history(files)[0]['missReason'], 'unknown')
        files['executor-inventory-0-1'] = {'runner.json': runner | dict(image='new')}
        self.assertEqual(history(files)[0]['missReason'], 'runner-mismatch')
        carried = [dict(name=name, run_attempt=1) for name in
                   ('Discover platforms and trusted main executions', 'Inventory checks and resolve native applications')]
        receipt['attempt'] = 2
        self.assertEqual(history(files, carried, attempt=2)[0]['missReason'], 'runner-mismatch')
        receipt.pop('attempt')
        files['executor-linux-1-1'] = {'runner.json': runner}
        self.assertEqual(history(files)[0]['missReason'], 'unknown')


if __name__ == '__main__':
    unittest.main()
