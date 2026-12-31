import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
EXPRESSION = re.compile(r'\$\{\{\s*(.*?)\s*\}\}')


def run_workflow_step(step, expressions, cwd, env):
    def resolve(text):
        return EXPRESSION.sub(lambda match: expressions[match.group(1)], str(text))

    step_env = {key: resolve(value) for key, value in step.get('env', {}).items()}
    result = subprocess.run(['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c', resolve(step['run'])],
                            cwd=cwd, env={**env, **step_env}, capture_output=True, text=True)
    if result.returncode != 0:
        raise AssertionError(f'"{step["name"]}" exited with status {result.returncode}: {result.stderr.strip()}')


class ReleaseWorkflowsTest(unittest.TestCase):
    def test_tags_use_the_commit_that_passed_the_build(self):
        workflow = yaml.safe_load((ROOT / '.github/workflows/create-version-tag.yml').read_text())
        checkout = next(step for step in workflow['jobs']['create-tag']['steps']
                        if step.get('uses', '').startswith('actions/checkout@'))
        self.assertEqual(checkout['with'].get('ref'), '${{ github.event.workflow_run.head_sha }}',
                         'A newer default-branch commit must not be tagged using an older build result')

    def test_tags_only_trusted_default_branch_builds(self):
        workflow = yaml.safe_load((ROOT / '.github/workflows/create-version-tag.yml').read_text())
        condition = workflow['jobs']['create-tag']['if']
        self.assertIn("github.event.workflow_run.event != 'pull_request'", condition,
                      'A fork pull request from a branch named main must not reach the tagging job')
        self.assertIn('github.event.workflow_run.head_repository.full_name == github.repository', condition,
                      'Only builds of this repository may move the release tags')

    def test_chained_build_tests_its_event_commit(self):
        workflow = yaml.safe_load((ROOT / '.github/workflows/build.yml').read_text())
        checkout = next(step for step in workflow['jobs']['build']['steps']
                        if step.get('uses', '').startswith('actions/checkout@'))
        self.assertEqual(checkout.get('with', {}).get('ref'), '${{ github.sha }}',
                         'A chained build must not silently switch to a newer default-branch commit')


class UpdateSummaryTest(unittest.TestCase):
    pull_request_url = 'https://github.com/example/repo/pull/42'

    def run_summary(self, target_version, merge_outcome='skipped'):
        workflow = yaml.safe_load((ROOT / '.github/workflows/update.yml').read_text())
        steps = {step.get('name'): step for step in workflow['jobs']['check-update']['steps']}
        with tempfile.TemporaryDirectory() as workdir:
            runner = pathlib.Path(workdir)
            (runner / 'release.json').write_text('{"version": "0.176.0"}\n')
            gh = runner / 'gh'
            gh.write_text('#!/bin/sh\nexit 1\n')
            gh.chmod(0o755)
            output = runner / 'check-output'
            output.touch()
            summary = runner / 'summary.md'
            env = {'PATH': f'{runner}{os.pathsep}{os.environ["PATH"]}'}
            run_workflow_step(steps['Check for new version'], {
                'github.event.inputs.version': target_version,
                'secrets.GITHUB_TOKEN': '',
            }, runner, {**env, 'GITHUB_OUTPUT': str(output)})

            outputs = dict(line.split('=', 1) for line in output.read_text().splitlines())
            run_workflow_step(steps['Summary'], {
                'steps.check.outputs.update_needed': outputs.get('update_needed', ''),
                'steps.check.outputs.current_version': outputs.get('current_version', ''),
                'steps.check.outputs.new_version': outputs.get('new_version', ''),
                'steps.merge.outcome': merge_outcome,
                'steps.create-pr.outputs.pull-request-url': '' if merge_outcome == 'skipped' else self.pull_request_url,
            }, runner, {**env, 'GITHUB_STEP_SUMMARY': str(summary)})
            return summary.read_text()

    def test_failed_update_does_not_report_a_merge(self):
        summary = self.run_summary('0.177.1', merge_outcome='skipped')

        self.assertNotIn('merged', summary.lower())
        self.assertIn('did not run', summary)
        self.assertIn('0.177.1', summary)

    def test_failed_or_cancelled_merge_links_to_the_pull_request_for_verification(self):
        for outcome in ('failure', 'cancelled'):
            with self.subTest(outcome=outcome):
                summary = self.run_summary('0.177.1', merge_outcome=outcome)

                self.assertNotIn('merged', summary.lower())
                self.assertIn('could not confirm', summary)
                self.assertIn(self.pull_request_url, summary)

    def test_successful_merge_reports_the_pull_request_and_versions(self):
        summary = self.run_summary('0.177.1', merge_outcome='success')

        self.assertIn('Merged', summary)
        self.assertIn(self.pull_request_url, summary)
        self.assertIn('0.176.0', summary)
        self.assertIn('0.177.1', summary)

    def test_failed_release_lookup_does_not_claim_the_package_is_current(self):
        summary = self.run_summary(target_version='')

        self.assertNotIn('up to date', summary.lower())
        self.assertIn('Check for new version', summary)

    def test_no_update_needed_reports_the_current_version(self):
        summary = self.run_summary('0.176.0')

        self.assertIn('Already up to date', summary)
        self.assertIn('0.176.0', summary)


class CreateVersionTagStepsTest(unittest.TestCase):
    def setUp(self):
        workdir = tempfile.TemporaryDirectory()
        self.addCleanup(workdir.cleanup)
        self.workdir = pathlib.Path(workdir.name)
        self.env = {
            **os.environ,
            'GIT_CONFIG_GLOBAL': os.devnull,
            'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_AUTHOR_NAME': 'Release Test',
            'GIT_AUTHOR_EMAIL': 'release-test@example.com',
            'GIT_COMMITTER_NAME': 'Release Test',
            'GIT_COMMITTER_EMAIL': 'release-test@example.com',
        }
        self.origin = self.workdir / 'origin.git'
        self.maintainer = self.workdir / 'maintainer'
        self.release_2_1_0, self.release_2_2_0 = self.publish_releases()

    def git(self, cwd, *args):
        result = subprocess.run(['git', *args], cwd=cwd, env=self.env, capture_output=True, text=True)
        if result.returncode != 0:
            self.fail(f'git {" ".join(args)} failed: {result.stderr.strip()}')
        return result.stdout.strip()

    def commit_release(self, version):
        (self.maintainer / 'release.json').write_text(json.dumps({'version': version}))
        self.git(self.maintainer, 'add', '-A')
        self.git(self.maintainer, 'commit', '-qm', f'Release {version}')
        return self.git(self.maintainer, 'rev-parse', 'HEAD')

    def publish_releases(self):
        self.git(self.workdir, 'init', '-q', '--bare', '-b', 'main', str(self.origin))
        self.git(self.workdir, 'clone', '-q', str(self.origin), str(self.maintainer))
        # Releases made before the helper existed have commits without it.
        release_2_1_0 = self.commit_release('2.1.0')
        (self.maintainer / 'scripts').mkdir()
        shutil.copy(ROOT / 'scripts/update-moving-tags.sh', self.maintainer / 'scripts')
        release_2_2_0 = self.commit_release('2.2.0')
        self.git(self.maintainer, 'push', '-q', 'origin', 'main')
        self.publish_tags(release_2_1_0, 'v2.1.0')
        return release_2_1_0, release_2_2_0

    def publish_tags(self, commit, *tags):
        for tag in tags:
            self.git(self.maintainer, 'tag', '-f', '-a', tag, '-m', tag, commit)
            self.git(self.maintainer, 'push', '-q', '--force', 'origin', f'refs/tags/{tag}')

    def published_commit(self, tag):
        return self.git(self.origin, 'rev-parse', f'{tag}^{{commit}}')

    def run_tag_steps(self, commit, version, tag_exists, step_names):
        workflow = yaml.safe_load((ROOT / '.github/workflows/create-version-tag.yml').read_text())
        steps = {step.get('name'): step for step in workflow['jobs']['create-tag']['steps']}
        expressions = {
            'steps.version.outputs.version': version,
            'steps.check-tag.outputs.exists': tag_exists,
            'steps.major.outputs.major': version.split('.')[0],
            'github.workflow_sha': self.release_2_2_0,
        }

        runner = self.workdir / 'runner'
        runner_temp = self.workdir / 'runner-temp'
        summary = self.workdir / 'summary.md'
        runner_temp.mkdir()
        self.git(self.workdir, 'clone', '-q', str(self.origin), str(runner))
        self.git(runner, 'checkout', '-q', '--detach', commit)
        for name in step_names:
            run_workflow_step(steps[name], expressions, runner, {
                **self.env,
                'RUNNER_TEMP': str(runner_temp),
                'GITHUB_STEP_SUMMARY': str(summary),
            })
        return summary.read_text()

    def test_rerun_of_build_without_helper_keeps_newer_release(self):
        self.publish_tags(self.release_2_2_0, 'v2.2.0', 'latest', 'v2')

        summary = self.run_tag_steps(self.release_2_1_0, '2.1.0', 'true',
                                     ['Configure git', 'Update moving tags', 'Summary'])

        for tag in ('latest', 'v2'):
            self.assertEqual(self.published_commit(tag), self.release_2_2_0,
                             f'A rerun of the 2.1.0 build must not move {tag} back')
            self.assertIn(f'| {tag} | {self.release_2_2_0[:7]} (newer release, unchanged) |', summary)

    def test_release_moves_both_tags_and_reports_them(self):
        self.publish_tags(self.release_2_1_0, 'latest', 'v2')

        summary = self.run_tag_steps(self.release_2_2_0, '2.2.0', 'false',
                                     ['Configure git', 'Create and push version tag', 'Update moving tags', 'Summary'])

        for tag in ('v2.2.0', 'latest', 'v2'):
            self.assertEqual(self.published_commit(tag), self.release_2_2_0)
        for tag in ('latest', 'v2'):
            self.assertIn(f'| {tag} | v2.2.0 |', summary)


if __name__ == '__main__':
    unittest.main()
