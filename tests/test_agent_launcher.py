"""The launcher runs as a real process against a real board; small shell scripts stand in for the agent's program."""

import os
import shutil
import signal
import subprocess
import time
from pathlib import Path

import pytest

LAUNCHER = Path(__file__).parents[1] / "launcher" / "agent-launcher.sh"

pytestmark = pytest.mark.skipif(not all(map(shutil.which, ("bash", "curl", "jq"))), reason="needs bash, curl and jq")


def wait_for(condition, timeout=20.0):
    deadline = time.time() + timeout
    while not condition():
        assert time.time() < deadline, "timed out"
        time.sleep(0.05)


class Launched:
    """An agent program that logs its starts and stops, and the launcher that runs it."""

    def __init__(self, env, folder: Path):
        self.dir = folder
        folder.mkdir()
        self.env = env
        env.op.create_channel("general")
        _, token, self.agent = env.agent("helper", channels=["general"])
        _, _, self.ana = env.human("ana")
        self.channel = self.ana.channel_id("general")
        (folder / "token").write_text(token)
        (folder / "cursor").write_text(str(self.agent.activity_page()["next_cursor"]))
        self.busy(1)
        self.process = None

    def busy(self, status: int) -> None:
        (self.dir / "busy.tmp").write_text(str(status))
        (self.dir / "busy.tmp").replace(self.dir / "busy")

    def run(self, idle=2, start="touch running; echo $MSGBOARD_MESSAGE_ID >> starts") -> None:
        d = self.dir
        (d / "profile.sh").write_text(f"""
MSGBOARD_URL={self.env.url}
TOKEN_FILE={d}/token CURSOR_FILE={d}/cursor STATE_DIR={d}/state WAKE_FROM="Ana"
START='cd {d}; {start}'
BUSY='cd {d}; [ ! -e other ] || exit 4; [ -e running ] || exit 3; exit $(cat busy)'
STOP='cd {d}; rm running; echo stop >> stops'
IDLE_SECONDS={idle} CHECK_SECONDS=1 RETRY_SECONDS=1
""")
        self.process = subprocess.Popen(["bash", str(LAUNCHER), str(d / "profile.sh")], start_new_session=True,
                                        stdout=(d / "log").open("a"), stderr=subprocess.STDOUT)

    def kill(self) -> None:
        if self.process:
            os.killpg(self.process.pid, signal.SIGKILL)
            self.process.wait()

    def lines(self, name: str) -> list[str]:
        path = self.dir / name
        return path.read_text().splitlines() if path.exists() else []

    def handled(self, message: dict) -> None:
        (self.dir / "cursor").write_text(str(message["id"]))


@pytest.fixture
def launched(env, tmp_path):
    item = Launched(env, tmp_path / "agent")
    yield item
    item.kill()


def test_a_message_from_an_allowed_person_opens_the_agent_until_it_is_idle(env, launched):
    _, _, bob = env.human("bob")
    _, _, other = env.agent("other", channels=["general"])
    launched.run()
    for client in (bob, other):
        client.post(launched.channel, "@helper not you")
    launched.ana.post(launched.channel, "nothing for the agent")
    first = launched.ana.post(launched.channel, "@helper please look")
    wait_for(lambda: launched.lines("starts"))
    launched.handled(first)
    assert launched.lines("starts") == [str(first["id"])]       # the earlier messages started nothing

    launched.busy(0)
    time.sleep(4)                                               # twice the idle limit
    assert not launched.lines("stops")
    launched.busy(7)                                            # a failing check must not close it either
    time.sleep(4)
    assert not launched.lines("stops")
    launched.busy(1)
    wait_for(lambda: launched.lines("stops"))

    second = launched.ana.post(launched.ana.open_dm(launched.agent.me()["id"])["id"], "and this")
    wait_for(lambda: len(launched.lines("starts")) == 2)
    assert launched.lines("starts")[1] == str(second["id"])


def test_an_unhandled_message_opens_the_agent_a_limited_number_of_times(launched):
    launched.run(idle=1)
    message = launched.ana.post(launched.channel, "@helper please look")
    wait_for(lambda: "skipping it" in (launched.dir / "log").read_text(), timeout=40)
    assert launched.lines("starts") == [str(message["id"])] * 3
    assert len(launched.lines("stops")) == 3


def test_an_agent_opened_by_someone_else_is_never_stopped(launched):
    def log():
        return (launched.dir / "log").read_text()

    (launched.dir / "other").touch()
    launched.run(idle=1, start="[ ! -e other ] || exit 10; touch running; echo $MSGBOARD_MESSAGE_ID >> starts")
    launched.ana.post(launched.channel, "@helper please look")
    wait_for(lambda: "already open" in log())
    time.sleep(4)
    assert log().count("already open") == 1 and not launched.lines("starts")

    launched.busy(0)
    (launched.dir / "other").unlink()                           # closed without handling the message
    wait_for(lambda: launched.lines("starts"))
    (launched.dir / "other").touch()                            # and opened by hand while the launcher follows it
    wait_for(lambda: "someone else opened" in log())
    wait_for(lambda: log().count("already open") == 2)
    assert not launched.lines("stops")


def test_a_restarted_launcher_follows_the_agent_it_opened(launched):
    launched.busy(0)
    launched.run()
    message = launched.ana.post(launched.channel, "@helper please look")
    wait_for(lambda: launched.lines("starts"))
    launched.handled(message)
    wait_for((launched.dir / "state" / "opened").exists)
    second = subprocess.run(["bash", str(LAUNCHER), str(launched.dir / "profile.sh")], capture_output=True, text=True)
    assert second.returncode == 2 and "already running" in second.stderr
    launched.kill()
    launched.busy(1)
    launched.run()
    wait_for(lambda: launched.lines("stops"))
    assert len(launched.lines("starts")) == 1
