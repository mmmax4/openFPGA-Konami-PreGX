# Read-only diagnostic, run ONLY after the fit service completes and under
# build/quartus.lock. Never qualifies enable function, phase, MCC or the fit.
# quartus_sta -t scripts/report_cen_controls.tcl
# Output must not exist: build/verification/m1b-cen-controls.

proc cen_field {s} { return [string map [list "\t" {\t} "\r" {\r} "\n" {\n}] $s] }
proc cen_bytes {p} { set f [open $p rb]; set s [read $f]; close $f; return $s }
proc cen_write {p s} { set f [open $p w]; puts $f $s; close $f }
proc cen_row {f values} {
    set escaped {}
    foreach v $values { lappend escaped [cen_field $v] }
    puts $f [join $escaped "\t"]
}

proc cen_edges {handle owner_kind owner_name node kind} {
    # The documented API returns a Tcl list of edge IDs, not a collection.
    foreach edge [get_node_info -$kind $node] {
        set src [get_edge_info -src $edge]
        set dst [get_edge_info -dst $edge]
        if {$src eq "" || $dst eq ""} { error "Empty edge endpoint $owner_name/$kind/$edge" }
        cen_row $handle [list $owner_kind $owner_name $node $kind $edge $src $dst \
            [get_node_info -type $src] [get_node_info -name $src] \
            [get_node_info -type $dst] [get_node_info -name $dst]]
    }
}

proc cen_main {} {
    global cen_root cen_dest cen_open cen_netlist cen_protected cen_before cen_handles
    package require ::quartus::project
    package require ::quartus::sta
    foreach cmd {get_registers foreach_in_collection get_register_info get_node_info \
        get_cell_info get_pin_info get_edge_info} {
        if {[llength [info commands $cmd]] == 0} { error "Required installed API unavailable: $cmd" }
    }
    cd [file join $cen_root projects]
    set cen_protected [list gaia_pocket.qpf gaia_pocket.qsf gaia_pocket.sdc \
        ../platform/pocket/bsp/pocket/sys_constr.sdc \
        ../build/verification/quartus-compile-inputs.json \
        output_files/gaia_pocket.rbf output_files/gaia_pocket.sof \
        output_files/gaia_pocket.fit.rpt output_files/gaia_pocket.sta.rpt \
        output_files/gaia_pocket.sta.summary]
    foreach p $cen_protected { dict set cen_before $p [cen_bytes $p] }
    project_open -revision gaia_pocket -error_on_incompatible_database gaia_pocket
    set cen_open 1
    create_timing_netlist
    set cen_netlist 1
    read_sdc
    update_timing_netlist

    foreach name {groups registers cell-pins edges} {
        set f [open [file join $cen_dest ${name}.tsv] w]
        dict set cen_handles $name $f
    }
    set groups [dict get $cen_handles groups]
    set regs [dict get $cen_handles registers]
    set pins [dict get $cen_handles cell-pins]
    set edges [dict get $cen_handles edges]
    cen_row $groups {group count unique_names query}
    cen_row $regs {group reg_name reg_id is_latch cell_id cell_name named_ena_pins observation}
    cen_row $pins {cell_id cell_name pin_id pin_name pin_suffix is_clock_pin named_ena_candidate}
    cen_row $edges {owner_kind owner_name owner_id edge_class edge_id src_id dst_id src_type src_name dst_type dst_name}
    set selectors [list \
        TG68K_INTERNAL_FF {*|TG68KdotC_Kernel:*|*} \
        PIX_SNAPSHOT {*|k055555_mixer:*|p_*} \
        PIX_ENCODE {*|k055555_mixer:*|pal_addr* *|k055555_mixer:*|s1_*} \
        TV80_GATED {core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|tv80_core:i_tv80_core|*} \
        TV80_DI_REG {core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|di_reg*} \
        TV80_STROBES {core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|iorq_n* core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|mreq_n* core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|rd_n* core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|wr_n*} \
        SDRAM_CUR {*|sdram_ctrl:*|cur[*]} \
        SDRAM_CUR_ONEHOT {*|sdram_ctrl:*|cur_onehot[*]} \
        SDRAM_LAST {*|sdram_ctrl:*|last[*]}]
    set cell_cache [dict create]
    foreach {group selector} $selectors {
        set count 0
        set names {}
        foreach_in_collection r [get_registers $selector] {
            incr count
            set name [get_register_info -name $r]
            if {$name eq ""} { error "Empty register name: $group/$r" }
            lappend names $name
            set cell [get_node_info -cell $r]
            if {$cell eq ""} { error "No parent cell for required register: $name" }
            set cell_name [get_cell_info -name $cell]
            if {$cell_name eq ""} { error "Empty cell name for $name" }
            # ENA naming is diagnostic only. A shared cell may contain multiple
            # FFs with distinct controls; this list does not establish binding.
            if {![dict exists $cell_cache $cell]} {
                set named_ena {}
                foreach_in_collection p [get_cell_info -in_pins $cell] {
                    set pin_name [get_pin_info -name $p]
                    set suffix [get_pin_info -suffix $p]
                    if {$pin_name eq ""} { error "Empty cell input pin: $cell_name/$p" }
                    set candidate [regexp -nocase {(^|[|:.])(ena[0-9]*|en|ce|clkena|clockenable)(\[[0-9]+\])?$} $pin_name]
                    if {$candidate} { lappend named_ena $pin_name }
                    cen_row $pins [list $cell $cell_name $p $pin_name $suffix \
                        [get_pin_info -is_clock_pin $p] $candidate]
                    foreach kind {clock_edges synch_edges asynch_edges} {
                        cen_edges $edges cell_input_pin $pin_name $p $kind
                    }
                }
                dict set cell_cache $cell $named_ena
            }
            set ena [dict get $cell_cache $cell]
            if {[llength $ena]} {
                set observation ENA_named_at_cell_binding_guard_phase_UNRESOLVED
            } else {
                set observation ENA_absent_D_feedback_or_other_implementation_UNRESOLVED
            }
            cen_row $regs [list $group $name $r [get_register_info -is_latch $r] \
                $cell $cell_name [join $ena {;}] $observation]
            # Own-register arcs preserve attachment, unlike guessing its CE
            # from every input of a cell containing several buried registers.
            foreach kind {clock_edges synch_edges asynch_edges} {
                foreach e [get_register_info -$kind $r] {
                    set src [get_edge_info -src $e]
                    set dst [get_edge_info -dst $e]
                    if {$src eq "" || $dst eq ""} { error "Empty register-edge endpoint: $name" }
                    cen_row $edges [list register $name $r $kind $e $src $dst \
                        [get_node_info -type $src] [get_node_info -name $src] \
                        [get_node_info -type $dst] [get_node_info -name $dst]]
                }
            }
        }
        cen_row $groups [list $group $count [llength [lsort -unique $names]] [list get_registers $selector]]
        flush $groups
        if {$count == 0} { error "Mandatory fitted CEN group is empty: $group" }
    }
    dict for {name f} $cen_handles { close $f }
    set cen_handles [dict create]
    delete_timing_netlist
    set cen_netlist 0
    project_close -dont_export_assignments
    set cen_open 0
    foreach p $cen_protected {
        if {[cen_bytes $p] ne [dict get $cen_before $p]} { error "Protected bytes changed: $p" }
    }
    cen_write [file join $cen_dest status.txt] \
        "query_status=complete\nprotected_files_unchanged=true\nenable_phase_proof=false\nfit_qualified=false\nhardware_verified=false\nscope=one-hop fitted register/control/data/clock arcs and cell input-pin inventory; ENA names are candidates, D-feedback/guard/phase and MCC validity require review\nreviewer=operator recorded by external runner"
    puts "CEN_CONTROLS_REPORTED query_status=complete enable_phase_proof=false fit_qualified=false"
}

set cen_root [file normalize [file join [file dirname [info script]] ..]]
set cen_dest [file join $cen_root build verification m1b-cen-controls]
set cen_open 0
set cen_netlist 0
set cen_protected {}
set cen_before [dict create]
set cen_handles [dict create]
if {[file exists $cen_dest]} {
    puts stderr "Output exists; archive before another diagnostic: $cen_dest"
    exit 1
}
file mkdir $cen_dest
set code [catch {cen_main} message options]
dict for {name f} $cen_handles {
    if {[catch {close $f} cleanup]} { set code 1; append message "\nClose $name failed: $cleanup" }
}
if {$cen_netlist} {
    if {[catch {delete_timing_netlist} cleanup]} { set code 1; append message "\nDelete netlist failed: $cleanup" }
}
if {$cen_open} {
    if {[catch {project_close -dont_export_assignments} cleanup]} { set code 1; append message "\nProject cleanup failed: $cleanup" }
}
# Check protected bytes on failures too; never hide an unexpected mutation.
dict for {p body} $cen_before {
    set abs [file join $cen_root projects $p]
    if {[catch {set actual [cen_bytes $abs]} err]} {
        set code 1; append message "\nProtected read failed $p: $err"
    } elseif {$actual ne $body} {
        set code 1; append message "\nProtected bytes changed: $p"
    }
}
if {$code} {
    cen_write [file join $cen_dest status.txt] \
        "query_status=failed\nenable_phase_proof=false\nfit_qualified=false\nerror=[cen_field $message]"
    puts stderr "CEN_CONTROLS_FAILED: $message"
    if {[dict exists $options -errorinfo]} { puts stderr [dict get $options -errorinfo] }
    exit 1
}
