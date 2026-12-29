# Breadboard simulation

The simulator works on named electrical nets. The breadboard planner checks
the layout against those nets separately. Contacts and jumpers are ideal.
These are numerical examples, with no hardware validation.

## Run from the repository root

```sh
infera run examples/breadboard_dc.infera div
infera run examples/magnet_sim.infera > magnet.csv
infera run examples/magnet_sim.infera --fine > magnet-fine.csv
infera run examples/magnet_sim.infera --ratings
infera run examples/magnet_sim.infera --svg hold > hold.svg
python3 test/breadboard_sim.py
```

Use `--fine` before any output option to halve all timesteps. SVG snapshots
accept startup, charge, settling, ready, kick, transfer, hold and release.
Kick picks the sampled peak, release the first sample after the input falls,
and the others the final sample of that phase. Hover over a jumper for its
net voltage and a part for its drop and signed current. The panel shows
simulated branches, including the external drive, coil resistance and
inductance (field). It highlights limits exceeded at the selected instant.
A terminal with no branch model has no current annotation.

The DC example also reads simple space-separated files through the
breadboard reader. It recognises R, L, C and independent V/I sources, with
0 or gnd as the reference. Use decimal values and r, k, meg, m, u, n or p
suffixes. The reader lowercases input, so M means milli. Use meg for mega.
Use `DC 5` or `5` for a 5 V supply. Capacitors open and inductors short at
equilibrium. Unsupported active devices, AC sources, inconsistent equations
and underdetermined networks produce errors.

## Reuse the transient solver

```sh
infera query examples/transient.infera 'bb.circuit div P S _, linear_netlist P S Circuit, step Circuit 5000 [] Nodes Readings?'
```

This takes one 5 ms step with an initially empty capacitor. The midpoint
is 1.25 V, approaching 2.5 V on subsequent steps. The linear adapter accepts
simple R, C, L, V and I values that convert exactly into the units below.
For nonlinear components and external wiring, construct explicit branches
as in `examples/magnet_sim.infera`. AC drive and automatic device inference
from part numbers are outside this example.

Call `step Parts Microseconds Previous Nodes Readings` from a module importing
`./transient`. Each part is `part Ref A B Model`, with unique references and
current positive from A to B. Include a gnd node. Supply ground numeric
inputs. Results are `node Name Nanovolts` and
`reading Ref DropNanovolts CurrentNanoamps Mode`. Pass the readings into the
next step, preserving references and polarities. Omitted initial conditions
are zero. Change independent sources between steps to drive a waveform.

| Model | Parameters |
| --- | --- |
| res | milliohms |
| cap, cap_nf | microfarads or nanofarads respectively |
| ind | microhenries |
| voltage, current | millivolts or milliamps respectively |
| diode, clamp | forward or shunt threshold in mV, slope resistance in milliohms |
| switch | control positive and negative nets, threshold in mV, closed milliohms |
| mos | gate net, gate-source threshold in mV, on milliohms. A is drain and B is source |

Backward Euler replaces each capacitor by its previous voltage plus
(dt/C) times current, and each inductor by (L/dt) times the current change.
Each region uses exact CLP(Q) equations with Kirchhoff current balance.
Round to nV and nA between steps. Small steps reduce numerical damping.
Gate and conduction decisions use rounded results. The solver retries
changed conduction states and falls back to enumerating on/off combinations.
That fallback is exponential. A step fails if it finds no consistent,
fully determined region. It returns the first consistent solution when
more than one exists. This method targets small circuits.

Use `check_limits Limits Readings Warnings` with `limit Ref Kind Max`.
Kinds are mv (absolute voltage), reverse_mv (reverse voltage), ma
(absolute current) and mw (positive absorbed power). Limits apply only
where supplied. Sampled power excludes thermal history, heating from
unmodelled losses, pulse derating and between-step peaks. A missing
reading for a requested limit fails the check.

## Magnet experiment

The adapter reads the magnet netlist and attaches a **hypothetical 10 Ω,
10 mH** series load between J1 and J2. J3 is driven relative to J4.
The supply is ideal 9 V. Starting with empty capacitors, charge for
545 s, drive the input at 5 V for 2 s, then observe 6 ms of release.
The coarse charge steps grow to 10 s. This schedule deliberately gives
the 10 F capacitor time to reach the clamp before the pulse.

Use `trace R L Factor Samples` in magnet_sim with milliohms, microhenries
and a positive subdivision factor that divides all phase timesteps.
The CLI and SVG captions describe the default load. The assumed MOS
threshold is 2.5 V with 30 milliohms on resistance. Both diodes use
350 mV plus 100 milliohms. U1 is a 2.5 V shunt with 100 milliohms
slope resistance. No gate capacitance, MOS body diode, regulator dynamics,
capacitor ESR, leakage, magnetic saturation or mechanical force is modelled.

| Sampled quantity | Default, 593 steps | Half step, 1,186 steps |
| --- | ---: | ---: |
| Coil peak | 850.65 mA | 852.00 mA |
| Time to peak from rising edge | 4.40 ms | 4.35 ms |
| First D2 current from rising edge | 110 ms | 109 ms |
| Coil current just before switch-off | 211.413 mA | 211.410 mA |
| First zero coil current after switch-off | 2.10 ms | 2.00 ms |

D2 supplies about 143 mA at the end of the pulse. R1 supplies most of
the remainder. D1 carries the winding current after switch-off. This is
a two-second observation, with no claim of indefinite hold or pull-in.

**R4 is the one flagged what-if.** Its value string specifies 150 Ω and
no wattage. The example assumes a 250 mW limit. Sampled dissipation is
about 540 mW at cold start and 283 mW at the end of the pulse. Confirm
the actual part rating. R1 peaks at about 808 mW against its 2 W label.
C1 and C2 reach 9 V against 16 V, C3 reaches 2.504 V against 2.7 V.
Other devices have no assigned limits. Passing these checks cannot
establish hardware safety or performance.
