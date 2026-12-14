#!/usr/bin/env python3
"""Read-only M5 diagnostics: every corner/check, uncapped endpoints, clocks and SDRAM.

This collects evidence; it does not qualify timing exceptions, a fit or hardware.
Prepare-only creates and syntax-checks the exact Tcl without invoking Quartus.
The lead must verify global host idleness before executing against a fitted DB.
"""
import argparse
from datetime import datetime, timezone
import fcntl
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

DEV = Path(__file__).resolve().parents[1]
TOOL = Path('/opt/intelFPGA_lite/21.1/quartus/bin/quartus_sta')
HELP = TOOL.parents[1] / 'common/tcl/internal/init/sta.cmds.hlp'


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def now():
    return datetime.now(timezone.utc).isoformat()


def need(value, message):
    if not value:
        raise ValueError(message)


def unchanged(hashes):
    return all(Path(p).is_file() and sha(p) == h for p, h in hashes.items())


def quote_tcl(value):
    # These strings are filesystem paths, not Tcl fragments. Reject uncommon
    # metacharacters rather than constructing unsafe/equivocal braced words.
    value = str(value)
    need(not any(c in value for c in '{}\\\n\r'), 'Unsupported Tcl path characters')
    return '{' + value + '}'


DIAGNOSTICS = r'''
# Command options are checked against the installed sta.cmds.hlp by the runner.
# In particular, pulse width is NOT a report_timing -min_pulse_width option.
proc m5_row {handle values} {
    set fields {}
    foreach item $values { lappend fields [cc_field $item] }
    puts $handle [join $fields "\t"]
}
proc m5_cone {name} {
    # Group by the owning fitted hierarchical instance. Exact endpoint and
    # every arrival/required node are retained; this is a grouping aid only.
    return [join [lrange [split $name |] 0 end-1] |]
}
proc m5_node {node} {
    if {$node eq ""} { return {} }
    return [get_node_info -name $node]
}
proc m5_clock {clock} {
    if {$clock eq ""} { return {} }
    return [get_clock_info -name $clock]
}
proc m5_paths {corner kind threshold} {
    global m5_dest m5_initial m5_max m5_counts m5_near
    set cap $m5_initial
    while {1} {
        # No -nworst, -pairs_only, -from/-to or clock filter: do not hide a
        # failing alternate path to an endpoint or a different clock domain.
        set command [list get_timing_paths -$kind -npaths $cap \
            -less_than_slack $threshold -detail full_path]
        set paths [uplevel #0 $command]
        set count [get_collection_size $paths]
        if {$count > $cap} { error "Path API exceeded requested cap: $kind $count/$cap" }
        m5_row $m5_counts [list $corner $kind $threshold $cap $count \
            [expr {$count == $cap}] $command]
        flush $m5_counts
        if {$count < $cap} { break }
        if {$cap >= $m5_max} {
            error "INCOMPLETE: corner$corner/$kind saturated $cap paths; increase --max-paths. No fit retry is justified by this truncated inventory."
        }
        set cap [expr {min($m5_max,2*$cap)}]
        # Only the final unsaturated collection is enumerated below.
    }
    set prefix [file join $m5_dest corner${corner}-${kind}]
    set endpoints [open ${prefix}-paths.tsv w]
    m5_row $endpoints {index slack_ns classification from to from_clock to_clock source_cone target_cone}
    set nodes [open ${prefix}-nodes.tsv w]
    m5_row $nodes {path side point_index node type rise_fall incremental_ns total_ns location}
    set index 0
    set negative 0
    set cones [dict create]
    foreach_in_collection path $paths {
        set slack [get_path_info -slack $path]
        if {![string is double -strict $slack] || $slack >= $threshold} {
            error "Path API returned nonnumeric/out-of-threshold slack: $kind $slack"
        }
        set classification [expr {$slack < 0 ? "negative" : "nearcritical"}]
        if {$slack < 0} { incr negative }
        set from [m5_node [get_path_info -from $path]]
        set to [m5_node [get_path_info -to $path]]
        set fc [m5_clock [get_path_info -from_clock $path]]
        set tc [m5_clock [get_path_info -to_clock $path]]
        m5_row $endpoints [list $index $slack $classification $from $to $fc $tc [m5_cone $from] [m5_cone $to]]
        dict incr cones [list [m5_cone $from] [m5_cone $to] $classification]
        foreach side {arrival required} {
            set pi 0
            foreach_in_collection point [get_path_info -${side}_points $path] {
                m5_row $nodes [list $index $side $pi \
                    [m5_node [get_point_info -node $point]] \
                    [get_point_info -type $point] [get_point_info -rise_fall $point] \
                    [get_point_info -incremental_delay $point] \
                    [get_point_info -total_delay $point] [get_point_info -location $point]]
                incr pi
            }
        }
        incr index
    }
    close $endpoints
    close $nodes
    if {$index != $count} { error "Path enumeration mismatch: $kind $index != $count" }
    set cf [open ${prefix}-cones.tsv w]
    m5_row $cf {source_cone target_cone classification paths}
    dict for {cone n} $cones { m5_row $cf [concat $cone [list $n]] }
    close $cf
    # The full-path textual report is supplemental; its count must agree with
    # the machine-readable collection. Raising cap proved no truncation.
    set result [report_timing -$kind -npaths $cap -less_than_slack $threshold \
        -detail full_path -file ${prefix}-full.rpt]
    if {[lindex $result 0] != $count} {
        error "get/report_timing disagree: corner$corner/$kind $count vs $result"
    }
    m5_row $m5_near [list $corner $kind $count $negative [expr {$count-$negative}] $cap complete]
    flush $m5_near
}
proc m5_pulse {corner threshold} {
    global m5_dest m5_initial m5_max m5_counts m5_near
    set cap $m5_initial
    while {1} {
        set rows [get_min_pulse_width -nworst $cap]
        set count [llength $rows]
        if {$count > $cap} { error "Pulse API exceeded requested cap" }
        m5_row $m5_counts [list $corner min_pulse_width ALL $cap $count \
            [expr {$count == $cap}] [list get_min_pulse_width -nworst $cap]]
        flush $m5_counts
        # -nworst returns the globally worst N checks. Require numeric,
        # monotone slacks before accepting the threshold boundary as proof
        # that omitted checks are healthy. Enumerating176617positivechecks
        # on fit13 hid no violations but cost four repeated queries/corner.
        set previous -Inf
        foreach row $rows {
            if {[llength $row] != 7} { error "Unexpected pulse row: $row" }
            set slack [lindex $row 0]
            if {![string is double -strict $slack] || $slack < $previous} {
                error "Pulse worst-N rows are not numeric/slack sorted; cannot certify cutoff"
            }
            set previous $slack
        }
        if {$count < $cap || ($count > 0 && $previous >= $threshold)} { break }
        if {$cap >= $m5_max} {
            error "INCOMPLETE: corner$corner/min_pulse_width saturated $cap checks below threshold; increase --max-paths"
        }
        set cap [expr {min($m5_max,2*$cap)}]
    }
    set prefix [file join $m5_dest corner${corner}-min_pulse_width]
    set f [open ${prefix}-paths.tsv w]
    m5_row $f {index slack_ns classification actual_width_ns required_width_ns pulse clock edge target target_cone}
    set selected 0
    set negative 0
    set targets {}
    set selected_rows {}
    set cones [dict create]
    foreach row $rows {
        if {[llength $row] != 7} { error "Unexpected installed pulse API row format: $row" }
        lassign $row slack actual required pulse clock edge target
        if {![string is double -strict $slack]} { error "Nonnumeric pulse slack: $row" }
        if {$slack >= $threshold} { continue }
        set classification [expr {$slack < 0 ? "negative" : "nearcritical"}]
        if {$slack < 0} { incr negative }
        m5_row $f [list $selected $slack $classification $actual $required $pulse $clock $edge $target [m5_cone $target]]
        lappend targets $target
        lappend selected_rows $row
        dict incr cones [list [m5_cone $target] $classification]
        incr selected
    }
    close $f
    set cf [open ${prefix}-cones.tsv w]
    m5_row $cf {target_cone classification checks}
    dict for {cone n} $cones { m5_row $cf [concat $cone [list $n]] }
    close $cf
    # Full clock arrival details only for relevant targets. This avoids giant
    # full-path reports for every healthy register while retaining ALL checks
    # below threshold. The complete unfiltered numeric query proved coverage.
    if {$selected} {
        set targets [lsort -unique $targets]
        # Verify the target-name API round trip. The unfiltered numeric rows
        # remain authoritative if a future tool changes target representation.
        set scoped [get_min_pulse_width -nworst $cap $targets]
        if {[llength $scoped] >= $cap} {error "Scoped pulse report unexpectedly saturated"}
        set scoped_selected {}
        foreach row $scoped {
            if {[llength $row] != 7} {error "Unexpected scoped pulse API row format"}
            if {[lindex $row 0] < $threshold} {lappend scoped_selected $row}
        }
        if {[lsort $scoped_selected] ne [lsort $selected_rows]} {
            error "Pulse targets did not round-trip; numeric full inventory retained, detailed report incomplete"
        }
        report_min_pulse_width -nworst $cap -detail full_path \
            -file ${prefix}-full.rpt $targets
    } else {
        cc_write ${prefix}-full.rpt "No pulse/period checks below $threshold ns; all $count unfiltered checks enumerated with cap $cap."
    }
    m5_row $m5_near [list $corner min_pulse_width $selected $negative \
        [expr {$selected-$negative}] $cap complete]
    flush $m5_near
}
proc m5_inventory {} {
    global cc_dest m5_dest m5_initial m5_max m5_threshold m5_other_threshold m5_counts m5_near
    set m5_dest $cc_dest
    foreach cmd {get_timing_paths get_min_pulse_width report_min_pulse_width \
        get_path_info get_point_info get_clock_info get_collection_size} {
        if {[llength [info commands $cmd]] != 1} { error "Missing installed API: $cmd" }
    }
    set m5_counts [open [file join $cc_dest path-limit-attempts.tsv] w]
    m5_row $m5_counts {corner category threshold_ns cap actual_count saturated command}
    set m5_near [open [file join $cc_dest path-coverage.tsv] w]
    m5_row $m5_near {corner category threshold_path_count negative_count nearcritical_count final_cap coverage}
    set ops [open [file join $cc_dest operating-conditions.tsv] w]
    m5_row $ops {corner model voltage temperature}
    set dq [get_registers {*|sdram_ctrl:*|dq_in[*]}]
    if {[get_collection_size $dq] != 16} { error "Expected16fittedSDRAMcaptureFF" }
    set sf [open [file join $cc_dest sdram-paths.tsv] w]
    m5_row $sf {corner model voltage temperature bit check paths slack_ns}
    set ef [open [file join $cc_dest diagnostic-errors.tsv] w]
    m5_row $ef {corner category error errorinfo}
    set failures 0
    set corner 0
    foreach_in_collection op [get_available_operating_conditions] {
        if {[catch {
            set_operating_conditions $op
            update_timing_netlist
        } message options]} {
            m5_row $ef [list $corner operating_condition $message [dict get $options -errorinfo]]
            incr failures
            incr corner
            continue
        }
        set model [get_operating_conditions_info -model $op]
        set voltage [get_operating_conditions_info -voltage $op]
        set temp [get_operating_conditions_info -temperature $op]
        m5_row $ops [list $corner $model $voltage $temp]
        # A saturated/unsupported category must not conceal diagnostics from
        # the remaining categories/corners. Record each real error, continue,
        # then fail the whole collector after all categories have been tried.
        foreach kind {setup hold recovery removal} {
            if {[catch {m5_paths $corner $kind [expr {$kind eq "setup" ? $m5_threshold : $m5_other_threshold}]} message options]} {
                m5_row $ef [list $corner $kind $message [dict get $options -errorinfo]]
                flush $ef
                incr failures
            }
        }
        if {[catch {m5_pulse $corner $m5_other_threshold} message options]} {
            m5_row $ef [list $corner min_pulse_width $message [dict get $options -errorinfo]]
            flush $ef
            incr failures
        }
        for {set bit 0} {$bit < 16} {incr bit} {
            set from [get_ports [format {dram_dq[%d]} $bit]]
            foreach check {setup hold} {
                set path [file join $cc_dest [format {corner%d-dq%02d-%s.rpt} $corner $bit $check]]
                if {[catch {
                    set result [report_timing -$check -from $from -to $dq \
                        -npaths 1 -detail full_path -file $path]
                    if {[lindex $result 0] != 1} { error "Missing DQ$bit $check corner$corner" }
                    m5_row $sf [list $corner $model $voltage $temp $bit $check [lindex $result 0] [lindex $result 1]]
                } message options]} {
                    m5_row $ef [list $corner dq${bit}-$check $message [dict get $options -errorinfo]]
                    incr failures
                }
            }
        }
        incr corner
    }
    close $sf
    close $ops
    close $m5_near
    close $m5_counts
    close $ef
    if {$corner != 4} { error "Expected exactly4fittedcorners, found $corner" }
    if {$failures} { error "INCOMPLETE: $failures diagnostics failed; inspect diagnostic-errors.tsv, remaining categories/corners were attempted" }
    cc_write [file join $cc_dest m5-coverage-status.txt] \
        "query_status=complete\ncorners=4\ncategories=setup,hold,recovery,removal,min_pulse_width\nsetup_threshold_ns=$m5_threshold\nother_threshold_ns=$m5_other_threshold\nendpoint_limit=none\nall_negative_paths_enumerated=true\nnearcritical_paths_enumerated=true\nfit_qualified=false\nhardware_verified=false"
}
'''


def make_tcl(fit, helper_root, out, args):
    cc = (helper_root / 'scripts/report_constraint_collections.tcl').read_text()
    cen = (helper_root / 'scripts/report_cen_controls.tcl').read_text()
    cen_defs = cen[:cen.index('proc cen_main')]
    begin = cen.index('    foreach name {groups registers cell-pins edges}')
    end = cen.index('    delete_timing_netlist', begin)
    cen_body = cen[begin:end]
    need(cc.count('    delete_timing_netlist\n') == 1, 'Changed helper netlist lifecycle')
    payload = '''
    set cen_dest $cc_dest
    set cen_handles [dict create]
''' + cen_body + '''
    report_clocks -file [file join $cc_dest clocks.rpt]
    set af [open [file join $cc_dest fitted-adapters.tsv] w]
    m5_row $af {selector register cell node_type location}
    foreach pattern {{*|k053936_roz:u_roz|inc*} {*|gaia_sound:u_snd|write_sel_k*}} {
        set regs [get_registers $pattern]
        if {[get_collection_size $regs] == 0} {error "Missing preserved adapter: $pattern"}
        foreach_in_collection r $regs {
            m5_row $af [list $pattern [get_register_info -name $r] \
                [get_cell_info -name [get_node_info -cell $r]] \
                [get_node_info -type $r] [get_node_info -location $r]]
        }
    }
    close $af
    if {$m5_diagnostic_error ne ""} {error $m5_diagnostic_error}
'''
    cc = cc.replace('    delete_timing_netlist\n', payload + '    delete_timing_netlist\n', 1)
    marker = '    cc_write [file join $cc_dest counts.tsv]'
    need(cc.count(marker) == 1, 'Changed helper collection inventory structure')
    early = '''    set m5_diagnostic_error {}
    if {[catch {m5_inventory} diagnostic_message diagnostic_options]} {
        set m5_diagnostic_error $diagnostic_message
        cc_write [file join $cc_dest m5-diagnostic-error.txt] \
            "$diagnostic_message\\n[dict get $diagnostic_options -errorinfo]"
    }
'''
    cc = cc.replace(marker, early + marker, 1)
    cc = cc.replace('set cc_root [file normalize [file join [file dirname [info script]] ..]]',
                    'set cc_root ' + quote_tcl(fit))
    cc = cc.replace('set cc_dest [file join $cc_root build verification constraint-collections]',
                    'set cc_dest ' + quote_tcl(out / 'reports'))
    return (cen_defs + '\n' + DIAGNOSTICS + '\n' +
            f'set m5_initial {args.initial_paths}\nset m5_max {args.max_paths}\n'
            f'set m5_threshold {args.near_ns}\nset m5_other_threshold {args.near_other_ns}\n' + cc)


def validate_tcl(tcl, out):
    checker = out / 'check-syntax.tcl'
    checker.write_text('set f [open [lindex $argv 0] r]\nset s [read $f]\nclose $f\n'
                       'if {![info complete $s]} {error "Incomplete generated Tcl"}\n'
                       'puts "TCL_INFO_COMPLETE=1 (syntax completeness only; no Quartus execution)"\n')
    interpreter = shutil.which('tclsh') or str(TOOL.parents[1] / 'linux64/tclsh')
    proc = subprocess.run([interpreter, str(checker), str(tcl)], capture_output=True, text=True)
    (out / 'syntax.log').write_text(proc.stdout + proc.stderr)
    need(proc.returncode == 0, 'Generated Tcl is not syntactically complete')
    return proc.returncode


def report_warnings(fit, out):
    rows = []
    for p in sorted((fit / 'projects/output_files').glob('gaia_pocket.*')):
        if p.suffix not in ('.rpt', '.summary'):
            continue
        for line_no, line in enumerate(p.read_text(errors='replace').splitlines(), 1):
            if re.search(r'\b(?:Critical )?Warning\b|\bError(?:\s*\(\d+\))?\s*:', line, re.I):
                rows.append({'path':str(p.relative_to(fit)), 'line':line_no, 'text':line})
    (out / 'fit-errors-warnings.json').write_text(json.dumps(rows, indent=2) + '\n')
    return len(rows)


def check_results(out, near_ns):
    import csv
    with (out / 'reports/path-coverage.tsv').open() as f:
        rows = list(csv.DictReader(f, delimiter='\t'))
    expected = {(str(c), k) for c in range(4)
                for k in ('setup','hold','recovery','removal','min_pulse_width')}
    need(len(rows) == 20 and {(r['corner'],r['category']) for r in rows} == expected,
         'Missing/duplicate corner/category coverage')
    need(all(r['coverage'] == 'complete' for r in rows), 'Incomplete coverage')
    with (out / 'reports/operating-conditions.tsv').open() as f:
        ops = list(csv.DictReader(f, delimiter='\t'))
    conditions = {(r['model'].lower(), float(r['voltage']), float(r['temperature'])) for r in ops}
    need(conditions == {('slow',1100.0,0.0),('slow',1100.0,85.0),
                        ('fast',1100.0,0.0),('fast',1100.0,85.0)},
         'Wrong fitted operating-condition set')
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('label')
    ap.add_argument('--fit-root', type=Path, required=True)
    ap.add_argument('--helper-root', type=Path, default=DEV,
                    help='Explicitly frozen source for existing Tcl inventory helpers')
    ap.add_argument('--output-root', type=Path, default=DEV / 'build/verification/m5-fit-review')
    ap.add_argument('--initial-paths', type=int, default=2048)
    ap.add_argument('--max-paths', type=int, default=262144,
                    help='Fail closed if still saturated; does not change or retry fit')
    ap.add_argument('--near-ns', type=float, default=0.5)
    ap.add_argument('--near-other-ns', type=float, default=0.05, help='Near-zero band for hold/recovery/removal/pulse; all negative checks always included')
    ap.add_argument('--timeout', type=int, default=1800)
    ap.add_argument('--prepare-only', action='store_true')
    args = ap.parse_args()
    need(re.fullmatch(r'[a-z0-9-]+', args.label), 'Fresh safe label required')
    need(1 <= args.initial_paths <= args.max_paths <= 16777216, 'Invalid diagnostic path bounds')
    need(0 < args.near_other_ns <= 2, 'Other near threshold must be in (0,2]ns')
    need(0 < args.near_ns <= 2, 'Near threshold must be in (0,2]ns')
    fit = args.fit_root.resolve()
    need(fit != DEV.parents[1], 'ROOT M1b must never be used as current fitted core')
    cp = fit / 'build/verification/quartus-compile-inputs.json'
    compiled = json.loads(cp.read_text())
    need(compiled['status'] == 'passed' and compiled['build_mode'] == 'compile'
         and compiled['inputs_unchanged'], 'A completed source-frozen full compile is required')
    protected = {str(fit/p):h for group in ('inputs','generated_inputs_after','artifacts_after')
                 for p,h in compiled[group].items()}
    protected[str(cp)] = sha(cp)
    need(unchanged(protected), 'Fitted inputs/generated MIF/artifacts differ from compile manifest')
    out = args.output_root.resolve() / args.label
    out.mkdir(parents=True, exist_ok=False)
    helpers = [args.helper_root.resolve() / ('scripts/' + p)
               for p in ('report_constraint_collections.tcl','report_cen_controls.tcl')]
    inputs = {str(p):sha(p) for p in [Path(__file__).resolve(), HELP] + helpers}
    record = {'schema':1, 'reviewer':'lead', 'fixture_author':'/root/verify_baseline',
              'scope':__doc__, 'started_utc':now(), 'fit_root':str(fit),
              'command':sys.argv, 'inputs_sha256':inputs, 'protected_sha256':protected,
              'passed':False, 'fit_qualified':False, 'hardware_verified':False,
              'state':'preparing', 'path_threshold_ns':args.near_ns,
              'other_path_threshold_ns':args.near_other_ns, 'pulse_coverage_proof':'Globally worst-N rows, monotone numeric slack, last returned >=threshold or query not saturated; omitted checks cannot be negative/nearzero',
              'initial_path_cap':args.initial_paths, 'maximum_path_cap':args.max_paths}
    def save():
        (out / 'manifest.json').write_text(json.dumps(record, indent=2) + '\n')
    save()
    rc = 1
    try:
        # Installed API help is itself hashed. No guessed option aliases.
        help_text = HELP.read_text()
        for api in ('get_timing_paths','get_path_info','get_point_info',
                    'get_min_pulse_width','report_min_pulse_width'):
            need('<' + api + '>' in help_text, 'Missing installed help for ' + api)
        tcl = out / 'review.tcl'
        tcl.write_text(make_tcl(fit, args.helper_root.resolve(), out, args))
        inputs[str(tcl)] = sha(tcl)
        record['syntax_exit'] = validate_tcl(tcl, out)
        record['error_warning_rows'] = report_warnings(fit, out)
        if args.prepare_only:
            rc = 0
            record['state'] = 'prepared_not_executed'
        else:
            need(shutil.disk_usage(out).free >= 256*1024**2, 'Need256MiBfreeforSTAevidence')
            inputs[str(TOOL)] = sha(TOOL)
            record['state'] = 'running'
            record['native_command'] = [str(TOOL),'-t',str(tcl)]
            save()
            with (fit / 'build/quartus.lock').open('w') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with (out / 'run.log').open('wb') as log:
                    try:
                        rc = subprocess.run(record['native_command'], cwd=fit/'projects',
                                            stdout=log, stderr=subprocess.STDOUT,
                                            timeout=args.timeout).returncode
                    except subprocess.TimeoutExpired:
                        rc = 124
            record['child_reaped'] = True
            record['native_exit'] = rc
            if rc == 0:
                record['coverage'] = check_results(out, args.near_ns)
                record['state'] = 'complete_awaiting_review'
            else:
                record['state'] = 'failed_incomplete'
    except Exception as exc:
        record['error'] = repr(exc)
        record['state'] = 'failed_incomplete'
        rc = 1
    finally:
        record['inputs_unchanged'] = unchanged(inputs)
        record['protected_unchanged'] = unchanged(protected)
        if not record['inputs_unchanged'] or not record['protected_unchanged']:
            rc = 1
            record['state'] = 'failed_guard'
        record.update(exit=rc, finished_utc=now(), passed=rc == 0 and not args.prepare_only,
                      prepared=rc == 0 and args.prepare_only,
                      outputs_sha256={str(p.relative_to(out)):sha(p) for p in sorted(out.rglob('*'))
                                      if p.is_file() and p.name not in ('manifest.json','exit')})
        save()
        (out / 'exit').write_text(str(rc) + '\n')
    print(json.dumps({k:record.get(k) for k in ('state','exit','passed','prepared','error')}))
    return rc


if __name__ == '__main__':
    raise SystemExit(main())
