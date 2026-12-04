# =============================================================================
# build_all_k.tcl -- Build bitstreams for K=3, 5, 7, 9 and the chip configuration
#
# Opens the existing Vivado project and iterates over the configurations,
# setting verilog_define per build, running synth+impl+bitstream, and copying
# the result to viterbi_ps7_k{name}.bit.  K=7 is also copied to
# viterbi_ps7.bit for backward compatibility.
#
#   3, 5, 7, 9   web-demo builds: trellis-capture taps (VITERBI_DBG), BER lanes
#                with 8-bit metrics
#   7chip        the decoder exactly as src/project.v defaults build it (K, D and
#                generators are read from that file): no debug taps, so 4-bit
#                metrics, and BER lanes set up like the chip's core. For
#                validating the tape-out RTL at speed (validate/run_validation.py).
#
# Usage:  vivado -mode batch -source scripts/build_all_k.tcl
#         (run from fpga/zynq_zc7020/)
#         set K_LIST="7chip" (or "7 9", ...) in the environment for a subset.
# =============================================================================

set proj_dir  "./vivado_project_ps7"
set proj_name "viterbi_ps7"

open_project "$proj_dir/$proj_name.xpr"

# Projects created before these files existed lack them (as in _rebuild.tcl).
set rtl_src  [file normalize "../../src"]
set fpga_src [file normalize "./src"]
foreach f {pm_shift.v survivor_latch.v ccsds_tx.v} {
    set p "$rtl_src/$f"
    if {[file exists $p] && [llength [get_files -quiet $p]] == 0} {
        add_files -norecurse -fileset sources_1 $p
        set_property file_type SystemVerilog [get_files $p]
        puts ">>> Added $f to project"
    }
}
foreach f {fb_tx_engine.v} {
    set p "$fpga_src/$f"
    if {[file exists $p] && [llength [get_files -quiet $p]] == 0} {
        add_files -norecurse -fileset sources_1 $p
        puts ">>> Added $f to project"
    }
}

# The chip's own parameters: defaults of tt_um_ashvin_viterbi in project.v
proc chip_params {file} {
    set fh [open $file r]; set src [read $fh]; close $fh
    set a [string first "module tt_um_ashvin_viterbi" $src]
    set head [string range $src $a [string first ") (" $src $a]]
    foreach {key name} {k K d D_TB g0 G0_OCT g1 G1_OCT} {
        if {![regexp "parameter\\s+$name\\s*=\\s*(\[^,\\s/\]+)" $head -> v]} {
            error "no default for $name in $file"
        }
        if {[regexp {^\d*'[oO]([0-7]+)$} $v -> digits]} {
            scan $digits %o v
        } elseif {[regexp {^\d*'[hH]([0-9a-fA-F]+)$} $v -> digits]} {
            scan $digits %x v
        } elseif {[regexp {^\d*'[dD](\d+)$} $v -> digits]} {
            set v $digits
        }
        set p($key) $v
    }
    return [list $p(k) $p(d) $p(g0) $p(g1)]
}
lassign [chip_params "$rtl_src/project.v"] chip_k chip_d chip_g0 chip_g1
set chip_wm 1
while {(1 << $chip_wm) <= 2 * $chip_k} { incr chip_wm }
set chip_txpar [expr {$chip_k == 7 ? 1 : 0}]
set chip_lanes 16
if {[info exists ::env(CHIP_LANES)]} { set chip_lanes $::env(CHIP_LANES) }
puts ">>> Chip parameters from project.v: K=$chip_k D=$chip_d G0=$chip_g0 G1=$chip_g1 (decimal), Wm=$chip_wm"

# Identity of the RTL built: first 32 bits of the git tree id of src/, 0 if
# src/ has uncommitted changes or git is not available. Read back at SRC_ID.
set src_hi 0
set src_lo 0
set src_tree "unknown"
if {[catch {
    set dirty [exec git -C $rtl_src status --porcelain -- .]
    set src_tree [string trim [exec git -C $rtl_src rev-parse HEAD:src]]
    if {$dirty eq ""} {
        scan [string range $src_tree 0 3] %x src_hi
        scan [string range $src_tree 4 7] %x src_lo
    } else {
        puts "WARNING: src/ has uncommitted changes, SRC_ID = 0"
        set src_tree "$src_tree+dirty"
    }
} err]} {
    puts "WARNING: could not read the git tree id of src/: $err"
}
puts ">>> src/ tree: $src_tree"

# Configs: {name K D G0_dec G1_dec BER_LANES DBG BER_WM BER_TXPAR VARIANT}
# K=7 generators: CCSDS 171/133 as masks on {state, new_bit} with the new bit
# in the LSB, i.e. octal 117/155 = 79/109, as the chip has them since 3afd32b.
# Optional: set ::env(K_LIST) "7 9" to build a subset.
set k_configs [list \
    {3  3  12  7    5    8  1  8  0  0} \
    {5  5  24  19   29   8  1  8  0  0} \
    {7  7  42  79   109  4  1  8  0  0} \
    {9  9  60  369  491  1  1  8  0  0} \
    [list 7chip $chip_k $chip_d $chip_g0 $chip_g1 $chip_lanes 0 $chip_wm $chip_txpar 1] \
]
if {[info exists ::env(K_LIST)]} {
    set sel {}
    foreach cfg $k_configs {
        if {[lindex $cfg 0] in $::env(K_LIST)} { lappend sel $cfg }
    }
    set k_configs $sel
}

set success_list {}
set fail_list {}

foreach cfg $k_configs {
    lassign $cfg name k_val d_val g0_val g1_val lanes dbg ber_wm ber_txpar variant

    puts "============================================="
    puts ">>> Building $name: K=$k_val (D=$d_val, G0=$g0_val, G1=$g1_val, BER lanes=$lanes, taps=$dbg)"
    puts "============================================="

    # Set verilog defines for this build
    set defines "K_SEL=$k_val D_TB_SEL=$d_val G0_SEL=$g0_val G1_SEL=$g1_val BER_LANES_SEL=$lanes"
    append defines " BER_WM_SEL=$ber_wm BER_TXPAR_SEL=$ber_txpar VARIANT_SEL=$variant"
    append defines " SRC_ID_HI=$src_hi SRC_ID_LO=$src_lo"
    if {$dbg} { append defines " VITERBI_DBG" }
    set_property verilog_define $defines [current_fileset]

    # Reset and launch synthesis
    reset_run synth_1
    launch_runs synth_1 -jobs 4
    wait_on_run synth_1

    if {[get_property STATUS [get_runs synth_1]] ne "synth_design Complete!"} {
        puts "ERROR: Synthesis failed for $name: [get_property STATUS [get_runs synth_1]]"
        lappend fail_list $name
        continue
    }
    puts ">>> $name synthesis OK"

    # Implementation + bitstream
    launch_runs impl_1 -to_step write_bitstream -jobs 4
    wait_on_run impl_1

    if {[get_property STATUS [get_runs impl_1]] ne "write_bitstream Complete!"} {
        puts "ERROR: Implementation failed for $name: [get_property STATUS [get_runs impl_1]]"
        lappend fail_list $name
        continue
    }

    # Copy bitstream with K suffix
    set bit_file [glob -nocomplain "$proj_dir/$proj_name.runs/impl_1/*.bit"]
    if {$bit_file ne ""} {
        set dst "$proj_dir/${proj_name}_k${name}.bit"
        file copy -force $bit_file $dst
        # Keep reports per build for utilization/timing review
        foreach rpt [glob -nocomplain "$proj_dir/$proj_name.runs/impl_1/*utilization_placed.rpt" \
                                      "$proj_dir/$proj_name.runs/impl_1/*timing_summary_routed.rpt"] {
            file copy -force $rpt "$proj_dir/k${name}_[file tail $rpt]"
        }
        set wns [get_property STATS.WNS [get_runs impl_1]]
        set whs [get_property STATS.WHS [get_runs impl_1]]
        set fh [open "$proj_dir/${proj_name}_k${name}.txt" w]
        puts $fh "name=$name\nk=$k_val\nd=$d_val\ng0=$g0_val\ng1=$g1_val\nber_lanes=$lanes\ntaps=$dbg"
        puts $fh "ber_wm=$ber_wm\nber_txpar=$ber_txpar\nvariant=$variant\nsrc_tree=$src_tree"
        puts $fh "wns_ns=$wns\nwhs_ns=$whs\nbuilt=[clock format [clock seconds] -format {%Y-%m-%d %H:%M:%S}]"
        close $fh
        puts ">>> Bitstream: $dst  (WNS $wns ns, WHS $whs ns)"
        lappend success_list $name

        # Backward compat: K=7 also gets the default name
        if {$name eq "7"} {
            file copy -force $bit_file "$proj_dir/$proj_name.bit"
            puts ">>> Backward compat copy: $proj_dir/$proj_name.bit"
        }
    } else {
        puts "WARNING: No bitstream found for $name"
        lappend fail_list $name
    }
}

# Clear defines back to default
set_property verilog_define "" [current_fileset]

puts ""
puts "============================================="
puts "Build summary"
puts "  Success: $success_list"
puts "  Failed:  $fail_list"
puts "============================================="
