"""Run with python3 -B tests/tern_integration.py and a local Tern 1.0.2 CLI."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def agent(name, log):
    def emit(**row):
        print(json.dumps({"jsonrpc": "2.0", **row}), flush=True)

    for line in sys.stdin:
        req = json.loads(line)
        if "id" not in req:
            continue
        result = {}
        if req["method"] == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {}}
        elif req["method"] == "session/new":
            result = {"sessionId": name}
        elif req["method"] == "session/prompt":
            text = "".join(item.get("text", "") for item in req["params"]["prompt"])
            with open(log, "a") as output:
                print(json.dumps([name, text]), file=output)
            answer = "parent-background" if name == "main" else "worker-result"
            emit(method="session/update", params={"sessionId": name, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": answer},
            }})
            result = {"stopReason": "end_turn"}
        emit(id=req["id"], result=result)


def fixture(base, locale="en", long_lists=False):
    tern = Path(shutil.which("tern")).resolve()
    config = base / "cfg"
    for directory in (config, base / "home", base / "tmp", base / "r"):
        directory.mkdir(exist_ok=True, mode=0o700)
    agents = [{"id": name, "name": name, "command": sys.executable, "env": {},
               "args": ["-B", str(Path(__file__).resolve()), name, str(base / "calls")]}
              for name in ("main", "editor")]
    (config / "settings.json").write_text(json.dumps({"agents": {"custom": agents}}))
    settings = base / "plugin.json"
    role = {"driver": "acp", "backend_mode": "registered", "command": ["tern", "acp", "editor"]}
    roles = {"editor": role}
    if long_lists:
        roles["editor"] = {**role, "models": [f"model-{i:02}" for i in range(40)]}
        roles.update({f"role-{i:02}": role for i in range(20)})
    settings.write_text(json.dumps({"schema_version": 1, "defaults": {"locale": locale}, "roles": roles}))
    return {
        "HOME": str(base / "home"), "TMPDIR": str(base / "tmp"), "XDG_RUNTIME_DIR": str(base / "r"),
        "TERN_CONFIG_DIR": str(config), "TERN_DELEGATE_CONFIG": str(settings),
        "TERN_DAEMON_SOCKET": str(base / "daemon.sock"), "PYTHONDONTWRITEBYTECODE": "1",
        "SHELL": "/bin/zsh", "PATH": f"{tern.parent}:{Path(sys.executable).parent}:/usr/bin:/bin",
        "LANG": "en_US.UTF-8",
    }


def lua(code):
    return f'carly lua "{code}"\ncarly ok\ncarly close\n'


def run(base, scenario, locale, long_lists=False):
    path = base / "check.txt"
    path.write_text("size 1440 920 1\nready\n" + scenario)
    subprocess.run(["tern", "plugin", "test", str(ROOT), str(path), "--out", str(base / "shots")],
                   env=fixture(base, locale, long_lists), cwd=base, timeout=90, check=True)


def elements(base, shot, key):
    report = base / "shots" / "check" / f"{shot}.layout.json"
    return [el for el in json.loads(report.read_text())["elements"]
            if el["visible"] and key in el["path"].split(">")[-1]]


def requests(base):
    return [json.loads(line) for line in (base / "calls").read_text().splitlines()]


def picker(base, locale):
    words = (("Off", "Snapshot", "Summarize", "Notify main", "Panel only") if locale == "en"
             else ("不带", "自动快照", "让主脑总结", "推回主会话", "仅面板查看"))
    scenario = lua("local w=cx.session:pane(cx.session:focused()); "
                   "main=cx.agents:start({prompt='source-prompt', cwd=w.cwd, "
                   "command='tern acp main', how='replace_if_alone'})")
    scenario += 'plugins expect "parent-background"\n'
    for shot, task, index in [("new", "verify-target", 3), ("warm", "warm-direct", 5)]:
        if shot == "warm":
            scenario += lua("for _,a in ipairs(cx.agents:list()) do if a.pane~=main then warm=a.pane end end; "
                            "assert(cx.layout:park(warm))")
            scenario += "wait 1300\n" + lua("assert(cx.session:pane(warm).parked)")
        scenario += "key Ctrl+Shift+d\nexpect-node .td-item.td-on\n"
        scenario += "".join(f'plugins expect "{word}"\n' for word in words)
        if shot == "warm":
            scenario += 'plugins expect "{}"\n'.format("Follow-up" if locale == "en" else "追问")
        scenario += f'shot {shot}\nclick ".td-deck .sf-editor"\ntype "{task}"\nkey Enter\nwait 600\n'
        # Bridge processes run on wall time, while plugin timers use Tern's scenario clock.
        tick = lua("for n=1,3 do pcall(function() await(plugins['tern-delegate'].list()) end) end")
        scenario += (tick + "wait 500\n") * 5
        scenario += lua("local ms=cx.agents:transcript(main); "
                        f"assert(ms[{index}] and ms[{index}].text:find('worker-result',1,true))")
    scenario += lua("assert(cx.session:pane(warm).parked)")
    run(base, scenario, locale)
    calls = requests(base)
    assert len(calls) == 10
    for i, suffix in enumerate(("", "-dark")):
        for shot, selected in (("new", [1, 3]), ("warm", [0, 3])):
            buttons = elements(base, shot + suffix, "td-seg-item")
            assert [n for n, b in enumerate(buttons) if ".td-on" in b["path"].split(">")[-1]] == selected
        start, task, notice, warm, done = calls[5 * i:5 * (i + 1)]
        assert start == ["main", "source-prompt"]
        assert task[0] == "editor" and task[1].count("<context_snapshot>") == 1
        background, instructions = task[1].split("</context_snapshot>")
        assert "source-prompt" in background and "parent-background" in background
        assert "verify-target" in instructions and warm == ["editor", "warm-direct"]
        for who, text in (notice, done):
            assert who == "main" and "worker-result" in text and "<context_snapshot>" not in text


def carly(base, locale):
    scenario = "split right\nready\nwait 400\n"
    scenario += lua("origin=cx.session:focused(); local p=plugins['tern-delegate']; "
                    "assert(not pcall(function() await(p.send('editor','reject',{name='fresh',notify_parent=true})) end)); "
                    "assert(await(p.send('editor','standalone',{name='audit', "
                    "title='Review recent changes and confirm layout'})).accepted)")
    scenario += 'plugins expect "worker-result"\nwait 1000\n'
    scenario += lua("worker=cx.session:focused(); assert(cx.session:pane(worker).kind=='agent')")
    scenario += "park\nwait 1300\n"
    scenario += lua("assert(cx.session:pane(worker).parked and not cx.session:tab_of(worker)); "
                    "assert(cx.layout:park(origin)); assert(not cx.session:tab_of(origin))")
    scenario += "wait 800\n"
    scenario += lua("local p=plugins['tern-delegate']; local rows=await(p.list()).workers; "
                    "assert(#rows==1 and rows[1].name=='audit' and rows[1].placement=='park'); "
                    "assert(await(p.show('audit','slot')).ok and not cx.session:pane(worker).parked)")
    scenario += "wait 600\n"
    scenario += lua("local p=plugins['tern-delegate']; "
                    "for _,o in ipairs({{notify_parent=true},{command='bad'},{backend='bad'},{host='bad'},{grant=true}}) do "
                    "assert(not pcall(function() await(p.send('audit','reject',o)) end)) end; "
                    "assert(await(p.send('audit','follow-up',{on_busy='queue'})).accepted)")
    scenario += 'plugins expect "follow-up"\nwait 1000\n'
    scenario += "widgets set tern-delegate/workers@text\nwidgets card tern-delegate/workers\n"
    scenario += "expect-node .wgc-plugin-act\nshot hover\n"
    scenario += lua("worker_tab=assert(cx.layout:move_to_new_tab(worker,nil,{focus=true}))")
    scenario += "wait 1800\n" + lua("assert(cx.session:tab_of(worker)==worker_tab and cx.session:focused()==worker)")
    scenario += lua("assert(await(plugins['tern-delegate'].list()).workers[1].placement=='child_tab')")
    run(base, scenario, locale)
    calls = requests(base)
    assert len(calls) == 4 and calls[1] == calls[3] == ["editor", "follow-up"], calls
    for suffix in ("", "-dark"):
        buttons = [b["rect"] for b in elements(base, "hover" + suffix, "wgc-plugin-act")]
        assert len(buttons) == 6 and buttons[0][1] < buttons[3][1]
        for row in (buttons[:3], buttons[3:]):
            assert len({(b[1], b[2]) for b in row}) == 1
            assert all(a[0] + a[2] < b[0] for a, b in zip(row, row[1:]))


def scrolling(base, locale):
    scenario = 'key Ctrl+Shift+d\nexpect-node .td-item.td-on\nplugins expect "model-02"\n'
    sizes = [("wide", 1440, 920, 450, 412), ("compact", 900, 554, 640, 205), ("phone", 440, 800, 220, 360)]
    for name, width, height, x, y in sizes:
        scenario += f"size {width} {height} 1\nwait 500\nexpect-node .td-stack\nmove {x} {y}\nshot {name}\n"
        scenario += f"wheel 0 2000\nwheel 0 2000\nwait 250\nshot {name}-end\n"
        scenario += f"wheel 0 -3000\nwheel 0 -3000\nwait 250\nshot {name}-top\n"
    scenario += "size 1440 920 1\nwait 500\n"
    scenario += """click ".glimpse .tn-gl[title='Keep in a new tab']"\nwait 1600\n"""
    scenario += lua("picker=cx.session:focused(); local p=cx.session:pane(picker); "
                    "assert(p.block=='tern-delegate.picker' and not p.floating)")
    scenario += "park\nwait 2000\n" + lua("assert(cx.session:pane(picker).parked and not cx.session:tab_of(picker))")
    run(base, scenario, locale, long_lists=True)
    for suffix in ("", "-dark"):
        for name, *_ in sizes:
            def rects(phase, key):
                return [e["rect"] for e in elements(base, name + phase + suffix, key)]

            for key in ("td-shell", "td-col-body", "td-col-bar-t", "td-seg-item"):
                assert rects("", key) == rects("-end", key) == rects("-top", key)
            roles, models = rects("", "td-stack")
            last_roles, last_models = rects("-end", "td-stack")
            assert roles == last_roles and models[1] - last_models[1] > 500
            assert [roles, models] == rects("-top", "td-stack")
            buttons = elements(base, name + suffix, "td-seg-item")
            assert [n for n, b in enumerate(buttons) if ".td-on" in b["path"].split(">")[-1]] == [0, 4]


def dock(direction):
    button = f".td-live-orientation[data-mode={direction}]"
    return (f"move 500 400\nwait 100\nexpect-node {button}\nclick {button}\n"
            f"expect-node .td-live-root[data-layout={direction}]\nwait 500\n")


def layout(base, locale):
    scenario = ("key Meta+Shift+y\nexpect-node .td-live-root[data-layout=right]\n"
                "expect-node .td-live-orientation[data-mode=auto][aria-pressed=true]\nwait 500\nshot sidebar\n")
    scenario += "move 1094 450\ndown\nmove 1024 450\nup\nwait 100\nshot resized\n"
    scenario += dock("bottom") + "shot tray\nmove 700 612\ndown\nmove 700 650\nup\nwait 100\nshot shorter\n"
    scenario += dock("right") + "shot restored\n" + dock("bottom") + "shot restored-tray\n"
    scenario += "focus down\n" + lua("live=cx.session:focused(); orig=cx.session:tab_of(live); "
                                     "assert(cx.session:pane(live).block=='tern-delegate.live'); "
                                     "home=assert(cx.layout:move_to_new_tab(live,nil,{focus=true}))")
    scenario += "wait 1800\n" + lua("assert(home~=orig and cx.session:tab_of(live)==home and cx.session:focused()==live)")
    scenario += "park\nwait 1800\n" + lua("assert(cx.session:pane(live).parked and not cx.session:tab_of(live)); "
                                         "assert(cx.layout:unpark(live,{focus=true})); assert(cx.session:tab_of(live)==orig)")
    scenario += "wait 1800\nexpect-node .td-live-root\n"
    run(base, scenario, locale)
    for suffix in ("", "-dark"):
        def share(shot, axis):
            panes = elements(base, shot + suffix, "tn-pane")
            assert len(panes) == 2
            return panes[1]["rect"][axis] / sum(p["rect"][axis] for p in panes)

        assert abs(share("sidebar", 2) - 0.24) < 0.01 and abs(share("tray", 3) - 0.35) < 0.01
        assert 0.28 < share("resized", 2) < 0.31 and 0.29 < share("shorter", 3) < 0.32
        assert abs(share("restored", 2) - share("resized", 2)) < 0.001
        assert abs(share("restored-tray", 3) - share("shorter", 3)) < 0.001


if __name__ == "__main__":
    if len(sys.argv) == 3:
        agent(*sys.argv[1:])
    else:
        for test in (scrolling, layout, carly, picker):
            for locale in ("en", "zh"):
                print(f"Testing {test.__name__} ({locale})", flush=True)
                with tempfile.TemporaryDirectory(prefix="td-", dir="/tmp") as folder:
                    test(Path(folder), locale)
