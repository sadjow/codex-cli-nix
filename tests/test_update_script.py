import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILD_ERROR = "error: 'libz' has been removed"

# Releases, hashes, and builds come from the network and the Nix store, so the
# commands that reach them are replaced and their invocations recorded.
COMMAND_STUB = '''#!/usr/bin/env bash
command="$(basename "$0") $*"
echo "$command" >> "$CALL_LOG"
case "$command" in
  "gh release view"*) echo "rust-v9.9.9" ;;
  nix-prefetch-url*) echo "0000000000000000000000000000000000000000000000000000" ;;
  "nix build"*)
    if [ -n "${BUILD_ERROR:-}" ]; then
      echo "$BUILD_ERROR" >&2
      exit 1
    fi
    ;;
esac
'''


class UpdateScriptTest(unittest.TestCase):
    def setUp(self):
        workdir = tempfile.TemporaryDirectory()
        self.addCleanup(workdir.cleanup)
        self.repository = pathlib.Path(workdir.name) / 'repository'
        self.commands = pathlib.Path(workdir.name) / 'commands'
        self.call_log = pathlib.Path(workdir.name) / 'calls.log'
        (self.repository / 'scripts').mkdir(parents=True)
        self.commands.mkdir()
        for path in ('package.nix', 'flake.nix', 'scripts/update.sh'):
            shutil.copy(ROOT / path, self.repository / path)
        for command in ('nix', 'nix-prefetch-url', 'gh'):
            stub = self.commands / command
            stub.write_text(COMMAND_STUB)
            stub.chmod(0o755)

    def run_update(self, **env):
        result = subprocess.run(
            ['bash', 'scripts/update.sh', '--version', '9.9.9'],
            cwd=self.repository,
            env={
                **os.environ,
                'PATH': f'{self.commands}{os.pathsep}{os.environ["PATH"]}',
                'CALL_LOG': str(self.call_log),
                **env,
            },
            capture_output=True,
            text=True,
        )
        return result, self.call_log.read_text().splitlines()

    def test_builds_are_verified_with_the_lock_that_is_published(self):
        result, calls = self.run_update()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        builds = [index for index, call in enumerate(calls) if call.startswith('nix build')]
        self.assertEqual(len(builds), 2, calls)
        self.assertLess(calls.index('nix flake update'), builds[0],
                        'A lock updated after the builds reaches main without any build')

    def test_failed_build_reports_its_error(self):
        result, _ = self.run_update(BUILD_ERROR=BUILD_ERROR)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(BUILD_ERROR, result.stdout + result.stderr,
                      'The update run must show why the build failed')


if __name__ == '__main__':
    unittest.main()
