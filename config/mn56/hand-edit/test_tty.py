"""Exercise the paid-edit confirmation on a real controlling terminal, offline."""
import errno
import os
import pty
import signal
import unittest
from unittest.mock import patch

import hand_edit


class ConfirmationTest(unittest.TestCase):
    def check_confirmation(self, reply, expected):
        pid, fd = pty.fork() if reply is not None else (os.fork(), None)
        if pid == 0:
            signal.alarm(5)
            try:
                if reply is None:
                    os.setsid()
                with patch.object(hand_edit.secrets, "token_hex", return_value="abcd1234"), \
                        patch.object(hand_edit.fal_edit.Fal, "submit") as submit:
                    try:
                        confirmed = hand_edit.tty_confirm("Confirm edit")
                    except OSError as exc:
                        if reply is not None or exc.errno != errno.ENXIO:
                            raise
                        confirmed = False  # main exits on a missing controlling terminal
                    self.assertIs(confirmed, expected)
                    submit.assert_not_called()
            except BaseException:
                os._exit(1)
            os._exit(0)

        if fd is not None:
            self.addCleanup(os.close, fd)
            prompt = b""
            try:
                while not prompt.endswith(b"to submit ONE paid edit: "):
                    chunk = os.read(fd, 1024)
                    if not chunk:
                        break
                    prompt += chunk
                os.write(fd, reply + b"\n")
            finally:
                _, status = os.waitpid(pid, 0)
            self.assertIn(b"Type abcd1234", prompt)
        else:
            _, status = os.waitpid(pid, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), 0)

    def test_correct_code(self):
        self.check_confirmation(b"abcd1234", True)

    def test_wrong_code(self):
        self.check_confirmation(b"deadbeef", False)

    def test_empty_line(self):
        self.check_confirmation(b"", False)

    def test_no_terminal(self):
        self.check_confirmation(None, False)
