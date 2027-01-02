"""Run with python3 test/breadboard_sim.py [infera]. No third-party dependencies."""
import csv
import io
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

EXAMPLES = Path(__file__).resolve().parents[1] / "examples"
BINARY = sys.argv[1] if len(sys.argv) > 1 else "infera"


def invoke(action, name, *args):
    return subprocess.run([BINARY, action, EXAMPLES / (name + ".infera"), *args],
                          text=True, capture_output=True, check=True, timeout=180).stdout


def expect(goal):
    answer = invoke("query", "magnet_sim", "once (" + goal + ")?")
    assert answer.strip() and "false." not in answer, (goal, answer)


def models():
    answers = invoke("query", "breadboard_dc")
    assert answers.count("> ") == 7 and "false." not in answers, answers
    # RC and RL at dt = tau have successive states of 1/2 and 3/4.
    expect("bb.circuit div P S _, tr.linear_netlist P S Ps, "
           "tr.step Ps 5000 [] V R, member (node mid 1250000000) V, "
           "tr.step Ps 5000 R W _, member (node mid 1875000000) W")
    expect('tr.linear_part (pt c c "100n" [a,gnd]) (part c a gnd (cap_nf 100))')
    expect("P = [part v a gnd (voltage 1000),part r a b (res 1000),part l b gnd (ind 1000)], "
           "tr.step P 1000 [] _ R, member (reading l _ 500000000 _) R, "
           "tr.step P 1000 R _ S, member (reading l _ 750000000 _) S")
    expect("tr.step [part i gnd a (current 1),part d a gnd (diode 350 1000)] 1 [] N _, "
           "member (node a 351000000) N")
    expect("tr.step [part v a gnd (voltage -5000),part d a gnd (diode 350 100)] 1 [] _ R, "
           "member (reading d _ 0 off) R")
    expect("tr.step [part i gnd a (current 10),part z a gnd (clamp 2500 100)] 1 [] N _, "
           "member (node a 2501000000) N")
    for kind in ["switch gate gnd 2000 1000", "mos gate 2000 1000"]:
        expect(f"P = [part r v a (res 1000),part v v gnd (voltage 1000),part q a gnd ({kind})], "
               "tr.step [part g gate gnd (voltage 3000)|P] 1 [] _ R, member (reading q _ 500000000 on) R, "
               "tr.step [part g gate gnd (voltage 0)|P] 1 R _ S, member (reading q _ 0 off) S")
    expect("not (tr.step [part v a gnd (voltage 1000),part w a gnd (voltage 2000)] 1 [] _ _)")
    expect("not (tr.step [part r a b (res 1000)] 1 [] _ _)")
    expect("tr.check_limits [limit r mv 999,limit r ma 100,limit r mw 99] "
           "[reading r 1000000000 100000000 passive] [exceeded r mv _ 999,exceeded r mw _ 99]")
    expect("tr.check_limits [limit c reverse_mv 0] [reading c -1 0 passive] [exceeded c reverse_mv _ 0]")
    print("DC, transient models, fault handling and rating thresholds passed", flush=True)


def trace(*options):
    data = invoke("run", "magnet_sim", *options)
    rows = list(csv.DictReader(io.StringIO(data)))
    assert len(rows) == (1186 if options else 593)
    assert all(int(a["time_us"]) < int(b["time_us"]) for a, b in zip(rows, rows[1:]))
    assert all(row["warnings"] == "1" for row in rows)
    peak = max(float(r["coil_A"]) for r in rows)
    assert 0.84 < peak < 0.86
    handoff = next(int(r["time_us"]) for r in rows if float(r["d2_A"]) > 0)
    assert 545105000 < handoff < 545115000
    hold = next(r for r in reversed(rows) if r["phase"] == "hold")
    amps = float(hold["coil_A"])
    assert 0.20 < amps < 0.22 and float(hold["d2_A"]) > 0.14
    # KCL at VCAP in the settled part of the pulse.
    assert abs(amps - float(hold["d2_A"]) - (9 - float(hold["vcap_V"])) / 100) < 0.001
    release = next(r for r in rows if r["phase"] == "release")
    assert float(release["d1_A"]) == float(release["coil_A"]) > 0.18
    assert float(release["drain_V"]) > float(release["vcap_V"]) + 0.35
    assert float(rows[-1]["coil_A"]) == 0
    print("Magnet trace passed", len(rows), peak, amps, flush=True)
    return peak, amps


def reports():
    limits = invoke("run", "magnet_sim", "--ratings")
    assert limits.count("exceeded") == 1 and "r4 mw" in limits.splitlines()[-1]
    svg = ET.fromstring(invoke("run", "magnet_sim", "--svg", "hold"))
    assert len(svg.findall(".//*[@class='wire']")) == 22
    assert len(svg.findall(".//*[@class='part']")) == 15
    titles = [t.text for t in svg.iter("{http://www.w3.org/2000/svg}title")]
    assert any(t.startswith("D2 ") and "V drop" in t and "mA" in t for t in titles)
    assert any("VCAP" in t and t.endswith(" V") for t in titles)
    assert "Above assumed limit    R4" in "".join(svg.itertext())
    print("Rating report and SVG overlays passed")


def netlist_files():
    """A netlist file that cannot be read to its end is refused, not
    planned or simulated from the lines before the bad one."""
    import tempfile
    good = b"R1 a b 1k\nC1 b gnd 100n\nV1 a gnd DC 5\n"
    with tempfile.TemporaryDirectory() as folder:
        whole, cut = Path(folder) / "whole.net", Path(folder) / "cut.net"
        whole.write_bytes(good)
        # Bytes that are not UTF-8 make the read of that line fail.
        cut.write_bytes(good + b"\xff\xfe\nR2 b gnd 1k\n")
        for name in ["breadboard", "breadboard_dc"]:
            run = lambda path: subprocess.run([BINARY, "run", EXAMPLES / (name + ".infera"), path],
                                             text=True, capture_output=True, timeout=180)
            fine, refused = run(whole), run(cut)
            assert fine.returncode == 0 and fine.stdout.strip(), (name, fine)
            assert refused.returncode == 2 and not refused.stdout and "read" in refused.stderr, (name, refused)
    print("Netlist files: a failed read is refused", flush=True)


if __name__ == "__main__":
    models()
    netlist_files()
    coarse = trace()
    fine = trace("--fine")
    assert all(abs(c - f) < 0.003 * f for c, f in zip(coarse, fine))
    reports()
