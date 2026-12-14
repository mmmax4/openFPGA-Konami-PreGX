# Read the existing fitted TimeQuest netlist. Run only after the build service
# finishes, under the same build/quartus.lock. No assignments are changed/exported.
# Output is an inventory, never an automatic timing/enable qualification.

proc cc_field {value} {
    return [string map [list "\t" {\t} "\r" {\r} "\n" {\n}] $value]
}

proc cc_read_bytes {path} {
    set handle [open $path rb]
    set body [read $handle]
    close $handle
    return $body
}

proc cc_write {path body} {
    set handle [open $path w]
    puts $handle $body
    close $handle
}

proc cc_inventory {dest label query required kind} {
    # All failures propagate: no fallback fabricated names or silent empty set.
    if {[catch {set collection [uplevel #0 $query]} message]} {
        error "Collection $label API query failed: $message"
    }
    set rows {}
    set count 0
    set names {}
    foreach_in_collection object $collection {
        if {$kind eq "registers"} {
            if {[catch {set name [get_register_info -name $object]} message]} {
                error "get_register_info -name failed for $label: $message"
            }
            if {[catch {set latch [get_register_info -is_latch $object]} message]} {
                error "get_register_info -is_latch failed for $label: $message"
            }
            set method get_register_info
        } else {
            if {[catch {set name [get_node_info -name $object]} message]} {
                error "get_node_info -name failed for $label: $message"
            }
            set latch not_queried_keeper
            set method get_node_info
        }
        if {$name eq ""} { error "Empty fitted name in $label" }
        lappend names $name
        lappend rows "[cc_field $label]\t[cc_field $kind]\t[cc_field $method]\t[cc_field $latch]\t[cc_field $name]"
        incr count
    }
    set rows [lsort $rows]
    cc_write [file join $dest ${label}.tsv] "collection\tkind\tname_api\tis_latch\tfitted_name\n[join $rows \n]"
    set unique [llength [lsort -unique $names]]
    set summary "[cc_field $label]\t[cc_field $kind]\t$count\t$unique\t$required\t[cc_field $query]"
    # Record even an empty mandatory query before raising the failure.
    set file [open [file join $dest counts.tsv] a]
    puts $file $summary
    close $file
    if {$required && $count == 0} { error "Mandatory collection $label is empty" }
    return $count
}

proc cc_main {} {
    global cc_root cc_dest cc_open cc_netlist
    package require ::quartus::project
    package require ::quartus::sta
    foreach command {get_registers get_keepers foreach_in_collection get_register_info get_node_info report_clock_transfers report_sdc} {
        if {[llength [info commands $command]] == 0} { error "Required installed API missing: $command" }
    }
    # The installed project API has no -read_only option. Prevent incompatible
    # database conversion, never set/export assignments, close without export.
    cd [file join $cc_root projects]
    set protected [list gaia_pocket.qpf gaia_pocket.qsf gaia_pocket.sdc \
        ../platform/pocket/bsp/pocket/sys_constr.sdc \
        ../build/verification/quartus-compile-inputs.json \
        output_files/gaia_pocket.rbf output_files/gaia_pocket.fit.rpt \
        output_files/gaia_pocket.sta.rpt output_files/gaia_pocket.sta.summary]
    set before [dict create]
    foreach path $protected { dict set before $path [cc_read_bytes $path] }

    project_open -revision gaia_pocket -error_on_incompatible_database gaia_pocket
    set cc_open 1
    create_timing_netlist
    set cc_netlist 1
    read_sdc
    update_timing_netlist

    cc_write [file join $cc_dest counts.tsv] "collection\tkind\tcount\tunique_names\trequired_nonempty\tquery"
    # Literal selectors are the current SDC selectors, including duplicated
    # fitted registers. Supplemental diagnostics are marked separately below.
    cc_inventory $cc_dest TG68K_INTERNAL_FF \
        [list get_registers {*|TG68KdotC_Kernel:*|*}] 1 registers
    cc_inventory $cc_dest TG68K_BOARD_FROM_KEEPERS \
        [list get_keepers {*|TG68KdotC_Kernel:*|*}] 1 keepers
    cc_inventory $cc_dest TG68K_BOARD_TO_KEEPERS \
        [list get_keepers {*|gaia_main:*|*}] 1 keepers
    cc_inventory $cc_dest PIX_SNAPSHOT \
        [list get_registers {*|k055555_mixer:*|p_*}] 1 registers
    cc_inventory $cc_dest PIX_ENCODE \
        [list get_registers {*|k055555_mixer:*|pal_addr* *|k055555_mixer:*|s1_*}] 1 registers
    cc_inventory $cc_dest SDRAM_LAST \
        [list get_registers {*|sdram_ctrl:*|last[*]}] 1 registers
    cc_inventory $cc_dest SD_GRANT \
        [list get_registers {*|sdram_ctrl:*|cur[*] *|sdram_ctrl:*|cur_onehot[*] *|sdram_ctrl:*|last[*]}] 1 registers
    cc_inventory $cc_dest TV80_GATED \
        [list get_registers {core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|tv80_core:i_tv80_core|*}] 1 registers
    cc_inventory $cc_dest TV80_DI_REG \
        [list get_registers {core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|di_reg*}] 1 registers
    cc_inventory $cc_dest TV80_STROBES \
        [list get_registers {core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|iorq_n* core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|mreq_n* core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|rd_n* core_top:ic|gaia_core:ga|gaia_sound:u_snd|tv80s_cen:u_cpu|wr_n*}] 1 registers
    # Supplemental split/coverage probes, not extra timing exceptions.
    cc_inventory $cc_dest SDRAM_CUR \
        [list get_registers {*|sdram_ctrl:*|cur[*]}] 1 registers
    cc_inventory $cc_dest SDRAM_CUR_ONEHOT \
        [list get_registers {*|sdram_ctrl:*|cur_onehot[*]}] 1 registers
    set dq_count [cc_inventory $cc_dest SDRAM_DQ_IN \
        [list get_registers {*|sdram_ctrl:*|dq_in[*]}] 1 registers]
    if {$dq_count != 16} { error "Expected 16 SDRAM dq_in registers; found $dq_count" }
    cc_inventory $cc_dest VBR_ALIAS_KEEPERS \
        [list get_keepers -nocase -nowarn {*|TG68KdotC_Kernel:*|*use_vbr_stackframe* *|TG68KdotC_Kernel:*|n9233*}] 0 keepers
    cc_write [file join $cc_dest vbr-scope.txt] \
        "Alias-name query only. Zero matches is NOT proof of constant zero. No constant/fanin propagation API was assumed. Source CPU00/VBR proof and fitted endpoint review remain separate."

    foreach check {setup hold recovery removal} {
        set target [file join $cc_dest clock-transfers-${check}.rpt]
        if {[catch {report_clock_transfers -$check -file $target} message]} {
            error "report_clock_transfers -$check failed: $message"
        }
        if {![file exists $target] || [file size $target] == 0} { error "Missing clock-transfer output: $check" }
    }
    foreach ignored {0 1} {
        set target [file join $cc_dest [expr {$ignored ? "ignored-sdc.rpt" : "effective-sdc.rpt"}]]
        if {$ignored} { set command [list report_sdc -ignored -file $target] } \
        else { set command [list report_sdc -file $target] }
        if {[catch {uplevel #0 $command} message]} { error "report_sdc query failed: $message" }
        if {![file exists $target] || [file size $target] == 0} { error "Missing SDC report" }
    }

    delete_timing_netlist
    set cc_netlist 0
    project_close -dont_export_assignments
    set cc_open 0
    foreach path $protected {
        if {[cc_read_bytes $path] ne [dict get $before $path]} {
            error "Protected project/artifact bytes changed: $path"
        }
    }
    cc_write [file join $cc_dest status.txt] \
        "query_status=complete\nfit_qualified=false\nhardware_verified=false\nprotected_files_unchanged=true\nscope=fitted collection names/counts and clock/SDC inventory only; no enable/fanin or full-fit proof\nreviewer=operator recorded by external runner"
    puts "CONSTRAINT_COLLECTIONS_REPORTED query_status=complete fit_qualified=false"
}

set cc_root [file normalize [file join [file dirname [info script]] ..]]
set cc_dest [file join $cc_root build verification constraint-collections]
set cc_open 0
set cc_netlist 0
if {[file exists $cc_dest]} {
    puts stderr "Output exists; preserve it before a new inventory: $cc_dest"
    exit 1
}
file mkdir $cc_dest
set code [catch {cc_main} message options]
if {$cc_netlist} {
    if {[catch {delete_timing_netlist} cleanup_error]} { set code 1; append message "\nNetlist cleanup failed: $cleanup_error" }
}
if {$cc_open} {
    if {[catch {project_close -dont_export_assignments} cleanup_error]} { set code 1; append message "\nProject cleanup failed: $cleanup_error" }
}
if {$code} {
    cc_write [file join $cc_dest status.txt] "query_status=failed\nfit_qualified=false\nerror=[cc_field $message]"
    puts stderr "CONSTRAINT_COLLECTIONS_FAILED: $message"
    if {[dict exists $options -errorinfo]} { puts stderr [dict get $options -errorinfo] }
    exit 1
}
