import pathlib
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

PLIST = plistlib.loads((ROOT / 'Resources/Info.plist').read_bytes())
BEFORE_PLACE = 'if ! /bin/mv "$STAGE" "$DEST"; then'  # the old app has just been moved aside
BEFORE_VERIFY = 'if ! /usr/bin/codesign --verify --strict "$DEST"; then'  # the new app has just been moved in


def make_bundle(path, marker):
    """An ad-hoc signed stand-in with the real identifier and version, so install.sh accepts it."""
    (path / 'Contents/MacOS').mkdir(parents=True)
    (path / 'Contents/Helpers').mkdir()
    (path / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': PLIST['CFBundleIdentifier'],
        'CFBundleShortVersionString': PLIST['CFBundleShortVersionString'],
        'CFBundleExecutable': 'VideoPrompter', 'CFBundlePackageType': 'APPL'}))
    for exe in (path / 'Contents/MacOS/VideoPrompter', path / 'Contents/Helpers/videoprompter'):
        exe.write_text('#!/bin/sh\necho ' + marker + '\n')
        exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '-s', '-', '--force', '--deep', str(path)], check=True, capture_output=True)


def run_installer(folder, inject_before=None, injection=''):
    """Runs the real install.sh, with one optional injected test line, against disposable folders.

    pgrep is faked so a copy of Video Prompter that is open on this Mac neither blocks the test nor is touched.
    """
    folder = pathlib.Path(folder)
    source = folder / 'source'
    (source / 'Resources').mkdir(parents=True)
    shutil.copy(ROOT / 'Resources/Info.plist', source / 'Resources/Info.plist')
    script = (ROOT / 'install.sh').read_text()
    if inject_before:
        assert script.count(inject_before) == 1, inject_before
        script = script.replace(inject_before, injection + '\n' + inject_before)
    (source / 'install.sh').write_text(script)
    tools = folder / 'tools'
    tools.mkdir()
    (tools / 'pgrep').write_text('#!/bin/sh\nexit 1\n')
    (tools / 'pgrep').chmod(0o755)
    (folder / 'stage').mkdir()
    make_bundle(folder / 'stage/Video Prompter.app', 'new')
    archive = folder / 'new.zip'
    subprocess.run(['/usr/bin/ditto', '-c', '-k', '--keepParent', str(folder / 'stage/Video Prompter.app'), str(archive)], check=True)
    make_bundle(folder / 'apps/Video Prompter.app', 'old')
    env = {'PATH': f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(folder),
           'VIDEOPROMPTER_INSTALL_ROOT': str(folder / 'apps'), 'VIDEOPROMPTER_BIN_DIR': str(folder / 'bin')}
    result = subprocess.run(['/bin/zsh', str(source / 'install.sh'), str(archive)], env=env, capture_output=True, text=True, timeout=60)
    return result, folder / 'apps/Video Prompter.app'


def marker(app):
    return (app / 'Contents/MacOS/VideoPrompter').read_text().split()[2]


def leftovers(folder):
    return list(pathlib.Path(folder, 'apps').glob('.videoprompter-install.*'))


def backups(folder):
    return list(pathlib.Path(folder, 'apps').glob('.Video Prompter previous.*/Video Prompter.app'))


class ReviewLaunchInstall(unittest.TestCase):
    def test_running_check_targets_launched_copy(self):
        source = (ROOT / 'Sources/VideoPrompterCLI/main.swift').read_text()
        line = next(line for line in source.splitlines() if '&& !ControlLaunch.isRunning(' in line)
        self.assertIn('app: launchApp', line)
        self.assertIn('appRunning(executable:', line)

    def test_failed_backup_removal_reports_failure(self):
        script = (ROOT / 'install.sh').read_text()
        tail = script[script.index('# The new app is installed and verified'):]
        block = tail[tail.index('if [[ -n "$BACKUP" && -e "$BACKUP" ]]'):]
        block = block[:block.index('\nfi') + 3] + '\nprint "Installed Video Prompter $ACTUAL_VERSION"\nprint "# ~/.codex/config.toml"'
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            backup = pathlib.Path(folder) / 'old.app'
            backup.mkdir()
            locked = backup / 'locked'
            locked.write_text('old')
            subprocess.run(['/usr/bin/chflags', 'uchg', str(locked)], check=True)
            try:
                result = subprocess.run(['/bin/zsh', '-c', block], env={'BACKUP': str(backup), 'BACKUP_DIR': folder, 'ACTUAL_VERSION': 'test'}, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0)
                self.assertIn("Installed Video Prompter", result.stdout)
                self.assertIn("config.toml", result.stdout)
                self.assertIn("could not be fully removed", result.stderr)
                self.assertNotIn('It is kept at', result.stderr)
            finally:
                subprocess.run(['/usr/bin/chflags', 'nouchg', str(locked)], check=False)

    def test_fixture_install_replaces_previous_app(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            result, dest = run_installer(folder)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(marker(dest), 'new')
            self.assertEqual(backups(folder), [])

    def test_signal_between_renames_restores_previous_app(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            result, dest = run_installer(folder, BEFORE_PLACE, 'kill -TERM $$')
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(dest.is_dir(), result.stderr)
            self.assertEqual(marker(dest), 'old')
            self.assertIn('Install interrupted; the previous app was restored.', result.stderr)
            self.assertEqual(backups(folder), [])
            self.assertEqual(leftovers(folder), [], 'the staging folder is cleaned up on a signal too')

    def test_signal_after_new_app_moved_in_restores_previous_app(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            result, dest = run_installer(folder, BEFORE_VERIFY, 'kill -INT $$')
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(marker(dest), 'old', result.stderr)
            self.assertIn('Install interrupted; the previous app was restored.', result.stderr)
            self.assertEqual(leftovers(folder), [])

    def test_signal_after_commit_keeps_new_app_and_names_remnants(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            result, dest = run_installer(folder, '# The new app is installed and verified', 'kill -HUP $$')
            self.assertEqual(result.returncode, 130)
            self.assertEqual(marker(dest), 'new', result.stderr)
            [backup] = backups(folder)
            self.assertIn('Remnants of the previous app may remain at ' + str(backup), result.stderr)

    def test_failed_restore_after_signal_names_the_backup(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            # Something claims the app path after the swap, so the previous app cannot go back.
            result, dest = run_installer(folder, BEFORE_PLACE, 'mkdir "$DEST"; kill -TERM $$')
            self.assertNotEqual(result.returncode, 0)
            [backup] = backups(folder)
            self.assertEqual(marker(backup), 'old')
            self.assertIn('could not be restored. It is kept at ' + str(backup), result.stderr)
            self.assertNotIn('was restored', result.stderr)

    def test_failed_rollback_is_not_reported_as_restored(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            locked = pathlib.Path(folder, 'apps/Video Prompter.app/Contents/locked')
            # Break the new copy's signature and lock one of its files, so the rollback cannot remove it.
            breakage = ('print x >> "$DEST/Contents/MacOS/VideoPrompter"; print x > "$DEST/Contents/locked"; '
                        '/usr/bin/chflags uchg "$DEST/Contents/locked"')
            try:
                result, dest = run_installer(folder, BEFORE_VERIFY, breakage)
                self.assertEqual(result.returncode, 1)
                [backup] = backups(folder)
                self.assertEqual(marker(backup), 'old')
                self.assertIn('Installed signature verification failed, and the previous app could not be restored. '
                              'It is kept at ' + str(backup), result.stderr)
                self.assertNotIn('was restored', result.stderr)
            finally:
                subprocess.run(['/usr/bin/chflags', 'nouchg', str(locked)], check=False, capture_output=True)

if __name__ == '__main__':
    unittest.main()
