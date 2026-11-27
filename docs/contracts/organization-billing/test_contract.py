#!/usr/bin/env python3
"""Standard-library contract tests for the Organization billing usage contract.

These tests pin the open contract that Workflow owns and that the Dashboard
v2 ingestion endpoint (POST /v1/clusters/{cluster_uuid}/usage/) and the
Controller usage outbox both implement. They use only the standard library:
a hand-rolled validator enforces the constraints that the schema files
declare, so both the schema documents and the example fixtures are under
test. A JSON-Schema validator can additionally consume the schema files
directly; these tests cover the pinned subset without third-party
dependencies.

Run from the repository root:

    python3 -m unittest docs/contracts/organization-billing/test_contract.py -v
"""

import json
import pathlib
import re
import unittest

HERE = pathlib.Path(__file__).resolve().parent

REQUIRED_EVENT_FIELDS = (
    'app_id', 'workspace', 'name', 'type', 'unit', 'usage', 'kwargs',
    'timestamp', 'identifier',
)
USAGE_TYPES = ('limits', 'network', 'volume', 'gateway')
USAGE_UNITS = ('number', 'bytes')
RESULT_STATUSES = ('accepted', 'pending', 'duplicate', 'rejected')
BATCH_MIN = 1
BATCH_MAX = 1000
UUID_RE = re.compile(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
SHA256_RE = re.compile(r'^[0-9a-f]{64}$')
USAGE_MAX = 2 ** 63 - 1


def load(name):
    path = HERE / name
    if not path.exists():
        raise FileNotFoundError(
            'contract file %s does not exist' % path.relative_to(HERE.parents[2]))
    return json.loads(path.read_text())


class UsageEventSchemaTests(unittest.TestCase):
    """The usage-event schema must pin the canonical producer contract."""

    @classmethod
    def setUpClass(cls):
        cls.schema = load('usage-event.schema.json')

    def test_pins_required_fields_without_unknowns(self):
        self.assertEqual(set(self.schema['required']), set(REQUIRED_EVENT_FIELDS))
        self.assertIs(self.schema['additionalProperties'], False)

    def test_pins_identifier_as_sha256_hex(self):
        prop = self.schema['properties']['identifier']
        self.assertEqual(prop['pattern'], '^[0-9a-f]{64}$')

    def test_pins_uuid_fields(self):
        for field in ('app_id', 'workspace'):
            self.assertEqual(self.schema['properties'][field]['format'], 'uuid')

    def test_pins_name_bounds(self):
        prop = self.schema['properties']['name']
        self.assertEqual(prop['minLength'], 1)
        self.assertEqual(prop['maxLength'], 64)

    def test_pins_type_and_unit_enums(self):
        self.assertEqual(self.schema['properties']['type']['enum'], list(USAGE_TYPES))
        self.assertEqual(self.schema['properties']['unit']['enum'], list(USAGE_UNITS))

    def test_pins_usage_as_bounded_nonnegative_integer(self):
        prop = self.schema['properties']['usage']
        self.assertEqual(prop['type'], 'integer')
        self.assertEqual(prop['minimum'], 0)
        self.assertEqual(prop['maximum'], USAGE_MAX)

    def test_pins_timestamp_as_nonnegative_integer(self):
        prop = self.schema['properties']['timestamp']
        self.assertEqual(prop['type'], 'integer')
        self.assertEqual(prop['minimum'], 0)

    def test_pins_kwargs_as_object(self):
        self.assertEqual(self.schema['properties']['kwargs']['type'], 'object')

    def test_pins_batch_definition_bounds(self):
        batch = self.schema['definitions']['usageBatch']
        self.assertEqual(batch['minItems'], 1)
        self.assertEqual(batch['maxItems'], 1000)
        self.assertEqual(batch['items'], {'$ref': '#'})


class UsageIngestResultSchemaTests(unittest.TestCase):
    """The ingest-result schema must pin the 202 acknowledgement envelope."""

    @classmethod
    def setUpClass(cls):
        cls.schema = load('usage-ingest-result.schema.json')

    def test_pins_results_envelope(self):
        self.assertEqual(self.schema['type'], 'object')
        self.assertEqual(self.schema['required'], ['results'])
        self.assertIs(self.schema['additionalProperties'], False)
        self.assertEqual(self.schema['properties']['results']['type'], 'array')

    def test_pins_result_row(self):
        row = self.schema['properties']['results']['items']
        self.assertEqual(set(row['required']), {'identifier', 'status'})
        self.assertIs(row['additionalProperties'], False)
        self.assertEqual(row['properties']['status']['enum'], list(RESULT_STATUSES))
        self.assertEqual(row['properties']['reason']['type'], 'string')


class EventValidator:
    """Hand-rolled validator for the constraints the usage-event schema pins."""

    @staticmethod
    def errors(event):
        if not isinstance(event, dict):
            return ['event must be a JSON object']
        errors = []
        for field in REQUIRED_EVENT_FIELDS:
            if field not in event:
                errors.append('missing required field %s' % field)
        for field in event:
            if field not in REQUIRED_EVENT_FIELDS:
                errors.append('unknown field %s' % field)
        if 'identifier' in event and (
                not isinstance(event['identifier'], str)
                or not SHA256_RE.match(event['identifier'])):
            errors.append('identifier must match ^[0-9a-f]{64}$')
        for field in ('app_id', 'workspace'):
            if field in event and (
                    not isinstance(event[field], str)
                    or not UUID_RE.match(event[field])):
                errors.append('%s must be a UUID string' % field)
        if 'name' in event and (
                not isinstance(event['name'], str)
                or not 1 <= len(event['name']) <= 64):
            errors.append('name must be a string of 1-64 characters')
        if 'type' in event and event['type'] not in USAGE_TYPES:
            errors.append('type must be one of %s' % ', '.join(USAGE_TYPES))
        if 'unit' in event and event['unit'] not in USAGE_UNITS:
            errors.append('unit must be one of %s' % ', '.join(USAGE_UNITS))
        if 'usage' in event:
            usage = event['usage']
            if isinstance(usage, bool) or not isinstance(usage, (int, float)):
                errors.append('usage must be a JSON number')
            elif not isinstance(usage, int):
                errors.append('usage must be an integer')
            elif usage < 0 or usage > USAGE_MAX:
                errors.append('usage must be an integer in [0, 2^63-1]')
        if 'timestamp' in event:
            stamp = event['timestamp']
            if isinstance(stamp, bool) or not isinstance(stamp, int) or stamp < 0:
                errors.append('timestamp must be a non-negative integer')
        if 'kwargs' in event and not isinstance(event['kwargs'], dict):
            errors.append('kwargs must be a JSON object')
        return errors


class NegativeEventTests(unittest.TestCase):
    """Events that violate the schema are rejected by the validator."""

    def _assert_rejected(self, mutate, needle):
        event = self._valid_event()
        mutate(event)
        errors = EventValidator.errors(event)
        self.assertTrue(errors, 'validator accepted an invalid event')
        self.assertTrue(
            any(needle in error for error in errors),
            'expected %r in %r' % (needle, errors))

    @staticmethod
    def _valid_event():
        return {
            'app_id': '6f9619ff-8b86-d011-b42d-00cf4fc964ff',
            'workspace': '7d3a6ff4-5a9d-45b0-8f2c-92e4c0a6c3e2',
            'name': 'billing-demo-app',
            'type': 'network',
            'unit': 'bytes',
            'usage': 1048576,
            'kwargs': {'path': '/'},
            'timestamp': 1767225600,
            'identifier': 'a' * 64,
        }

    def test_missing_required_field(self):
        self._assert_rejected(
            lambda e: e.pop('identifier'), 'missing required field identifier')

    def test_unknown_field(self):
        self._assert_rejected(
            lambda e: e.update(cluster='alpha'), 'unknown field cluster')

    def test_non_uuid_app_id(self):
        self._assert_rejected(
            lambda e: e.update(app_id='not-a-uuid'), 'app_id must be a UUID')

    def test_non_uuid_workspace(self):
        self._assert_rejected(
            lambda e: e.update(workspace='11111111'), 'workspace must be a UUID')

    def test_identifier_not_hex(self):
        self._assert_rejected(
            lambda e: e.update(identifier='z' * 64), 'identifier must match')

    def test_identifier_too_short(self):
        self._assert_rejected(
            lambda e: e.update(identifier='a' * 32), 'identifier must match')

    def test_negative_usage(self):
        self._assert_rejected(lambda e: e.update(usage=-1), 'usage must be')

    def test_fractional_usage(self):
        self._assert_rejected(lambda e: e.update(usage=1.5), 'usage must be')

    def test_usage_over_max(self):
        self._assert_rejected(
            lambda e: e.update(usage=USAGE_MAX + 1), 'usage must be')

    def test_unknown_type(self):
        self._assert_rejected(
            lambda e: e.update(type='cpu'), 'type must be one of')

    def test_unknown_unit(self):
        self._assert_rejected(
            lambda e: e.update(unit='seconds'), 'unit must be one of')

    def test_kwargs_not_object(self):
        self._assert_rejected(
            lambda e: e.update(kwargs=['/']), 'kwargs must be a JSON object')

    def test_negative_timestamp(self):
        self._assert_rejected(
            lambda e: e.update(timestamp=-1), 'timestamp must be')

    def test_fractional_timestamp(self):
        self._assert_rejected(
            lambda e: e.update(timestamp=1767225600.5), 'timestamp must be')

    def test_non_object_event(self):
        self.assertEqual(
            EventValidator.errors(['not', 'an', 'object']),
            ['event must be a JSON object'])

    def test_valid_event_passes(self):
        self.assertEqual(EventValidator.errors(self._valid_event()), [])


class UsageExampleTests(unittest.TestCase):
    """usage-examples.json must be schema-conform and semantically correct."""

    @classmethod
    def setUpClass(cls):
        cls.doc = load('usage-examples.json')
        cls.scenarios = {s['name']: s for s in cls.doc['scenarios']}

    def test_expected_scenarios_present(self):
        for name in (
                'attributed-usage-accepted', 'unknown-workspace-pending',
                'uncovered-timestamp-pending', 'late-usage-historical-attribution',
                'duplicate-redelivery', 'changed-payload-rejected',
                'within-batch-conflict-rejected',
                'same-identifier-other-cluster-accepted'):
            self.assertIn(name, self.scenarios)

    def test_every_scenario_declares_delivering_cluster(self):
        clusters = {c['uuid'] for c in load('workspace-binding-examples.json')['clusters']}
        for scenario in self.doc['scenarios']:
            self.assertIn(scenario['cluster_uuid'], clusters)

    def test_every_request_is_a_batch_within_bounds(self):
        for scenario in self.doc['scenarios']:
            request = scenario['request']
            self.assertIsInstance(request, list, scenario['name'])
            self.assertTrue(
                BATCH_MIN <= len(request) <= BATCH_MAX,
                'batch size out of bounds in %s' % scenario['name'])

    def test_every_request_event_is_schema_valid(self):
        for scenario in self.doc['scenarios']:
            for event in scenario['request']:
                self.assertEqual(
                    EventValidator.errors(event), [],
                    'invalid event in %s' % scenario['name'])

    def test_result_identifier_coverage_is_exact(self):
        for scenario in self.doc['scenarios']:
            request_ids = {event['identifier'] for event in scenario['request']}
            rows = scenario['response']['results']
            row_ids = [row['identifier'] for row in rows]
            self.assertEqual(set(row_ids), request_ids, scenario['name'])
            self.assertEqual(len(row_ids), len(set(row_ids)), scenario['name'])
            self.assertEqual(
                len(rows), len(request_ids),
                'one row per unique identifier in %s' % scenario['name'])

    def test_every_status_appears_across_scenarios(self):
        seen = {row['status']
                for s in self.doc['scenarios']
                for row in s['response']['results']}
        self.assertEqual(seen, set(RESULT_STATUSES))

    def test_reason_only_on_pending_and_rejected_rows(self):
        for scenario in self.doc['scenarios']:
            for row in scenario['response']['results']:
                if row['status'] in ('pending', 'rejected'):
                    self.assertIn('reason', row, scenario['name'])
                else:
                    self.assertNotIn('reason', row, scenario['name'])

    def test_attributed_scenario_all_accepted(self):
        rows = self.scenarios['attributed-usage-accepted']['response']['results']
        self.assertTrue(all(r['status'] == 'accepted' for r in rows))

    def test_unknown_workspace_is_pending_with_reason(self):
        rows = self.scenarios['unknown-workspace-pending']['response']['results']
        self.assertEqual([r['status'] for r in rows], ['pending'])
        self.assertEqual(
            rows[0]['reason'], 'no covering workspace binding')

    def test_unknown_workspace_scenario_targets_registered_workspace(self):
        scenario = self.scenarios['unknown-workspace-pending']
        registered = {
            (w['cluster_uuid'], w['workspace_uuid'])
            for w in load('workspace-binding-examples.json')['workspaces']}
        event = scenario['request'][0]
        self.assertIn(
            (scenario['cluster_uuid'], event['workspace']), registered,
            'the never-bound workspace must be registered in the fixtures')

    def test_scenario_ordering_is_documented(self):
        ordering = self.doc['ordering']
        self.assertIn('in order', ordering)
        self.assertIn('attributed-usage-accepted', ordering)

    def test_uncovered_timestamp_is_pending_with_reason(self):
        rows = self.scenarios['uncovered-timestamp-pending']['response']['results']
        self.assertEqual([r['status'] for r in rows], ['pending'])
        self.assertEqual(
            rows[0]['reason'], 'no covering workspace binding')

    def test_late_usage_is_accepted(self):
        rows = self.scenarios['late-usage-historical-attribution']['response']['results']
        self.assertEqual([r['status'] for r in rows], ['accepted'])

    def test_duplicate_has_no_reason(self):
        rows = self.scenarios['duplicate-redelivery']['response']['results']
        self.assertEqual([r['status'] for r in rows], ['duplicate'])

    def test_changed_payload_is_rejected_with_reason(self):
        rows = self.scenarios['changed-payload-rejected']['response']['results']
        self.assertEqual([r['status'] for r in rows], ['rejected'])
        self.assertEqual(
            rows[0]['reason'], 'payload mismatch for known identifier')

    def test_within_batch_conflict_yields_single_rejected_row(self):
        scenario = self.scenarios['within-batch-conflict-rejected']
        rows = scenario['response']['results']
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]['status'], 'rejected')

    def test_duplicate_shares_identifier_with_accepted_scenario(self):
        duplicate = self.scenarios['duplicate-redelivery']
        accepted = self.scenarios['attributed-usage-accepted']
        self.assertEqual(
            duplicate['request'][0]['identifier'],
            accepted['request'][0]['identifier'])

    def test_same_identifier_on_other_cluster_is_fresh_event(self):
        scenario = self.scenarios['same-identifier-other-cluster-accepted']
        rows = scenario['response']['results']
        self.assertEqual([r['status'] for r in rows], ['accepted'])
        accepted = self.scenarios['attributed-usage-accepted']
        self.assertEqual(
            scenario['request'][0]['identifier'],
            accepted['request'][0]['identifier'])
        self.assertNotEqual(scenario['cluster_uuid'], accepted['cluster_uuid'])

    def test_changed_payload_differs_from_accepted_payload(self):
        changed = self.scenarios['changed-payload-rejected']['request'][0]
        accepted = self.scenarios['attributed-usage-accepted']['request'][0]
        self.assertEqual(changed['identifier'], accepted['identifier'])
        self.assertNotEqual(changed['usage'], accepted['usage'])

    def test_batch_bound_is_documented_in_readme(self):
        text = (HERE / 'README.md').read_text()
        self.assertTrue(
            '1-1000' in text or '1–1000' in text,
            'README must document the 1-1000 batch bound')


class WorkspaceBindingExampleTests(unittest.TestCase):
    """workspace-binding-examples.json must pin attribution invariants."""

    @classmethod
    def setUpClass(cls):
        cls.doc = load('workspace-binding-examples.json')
        cls.bindings = cls.doc['bindings']
        cls.by_pair = {}
        for binding in cls.bindings:
            cls.by_pair.setdefault(
                (binding['cluster_uuid'], binding['workspace_uuid']),
                []).append(binding)

    def test_binding_fields(self):
        for binding in self.bindings:
            for field in ('organization_uuid', 'cluster_uuid', 'workspace_uuid',
                          'effective_from'):
                self.assertIn(field, binding)
            if binding.get('effective_to') is not None:
                self.assertIsInstance(binding['effective_to'], int)
                self.assertGreater(binding['effective_to'], binding['effective_from'])

    def test_referential_integrity(self):
        orgs = {o['uuid'] for o in self.doc['organizations']}
        clusters = {c['uuid'] for c in self.doc['clusters']}
        workspaces = {(w['cluster_uuid'], w['workspace_uuid'])
                      for w in self.doc['workspaces']}
        for binding in self.bindings:
            self.assertIn(binding['organization_uuid'], orgs)
            self.assertIn(binding['cluster_uuid'], clusters)
            self.assertIn(
                (binding['cluster_uuid'], binding['workspace_uuid']), workspaces)

    def test_at_most_one_open_binding_per_pair(self):
        for pair, intervals in self.by_pair.items():
            open_count = sum(1 for b in intervals if b.get('effective_to') is None)
            self.assertLessEqual(open_count, 1, pair)

    def test_intervals_never_overlap(self):
        for pair, intervals in self.by_pair.items():
            ordered = sorted(intervals, key=lambda b: b['effective_from'])
            for previous, current in zip(ordered, ordered[1:]):
                self.assertIsNotNone(previous.get('effective_to'), pair)
                self.assertLessEqual(
                    previous['effective_to'], current['effective_from'],
                    'overlapping intervals for %s' % (pair,))

    def test_rebind_boundary_is_present(self):
        # one interval's effective_to equals the next interval's effective_from
        for intervals in self.by_pair.values():
            ordered = sorted(intervals, key=lambda b: b['effective_from'])
            for previous, current in zip(ordered, ordered[1:]):
                if previous['effective_to'] == current['effective_from']:
                    return
        self.fail('no adjacent intervals share the [from, to) boundary')

    def test_equal_workspace_uuid_on_different_clusters(self):
        workspace_uuids = {w['workspace_uuid'] for w in self.doc['workspaces']}
        shared = None
        for uuid_value in workspace_uuids:
            clusters = {w['cluster_uuid'] for w in self.doc['workspaces']
                        if w['workspace_uuid'] == uuid_value}
            if len(clusters) > 1:
                shared = uuid_value
                break
        self.assertIsNotNone(
            shared, 'fixtures must show one workspace UUID on two clusters')
        pairs = {pair for pair in self.by_pair if pair[1] == shared}
        self.assertGreaterEqual(len(pairs), 2)

    def test_lifecycle_scenarios_present(self):
        names = {entry['name'] for entry in self.doc['lifecycle']}
        self.assertIn('unbind-archive-no-deletion', names)
        for entry in self.doc['lifecycle']:
            self.assertTrue(entry.get('invariants'), entry['name'])

    def test_unbind_archive_documents_no_resource_deletion(self):
        entry = next(e for e in self.doc['lifecycle']
                     if e['name'] == 'unbind-archive-no-deletion')
        self.assertTrue(any('delet' in invariant.lower()
                            for invariant in entry['invariants']))


if __name__ == '__main__':
    unittest.main()
