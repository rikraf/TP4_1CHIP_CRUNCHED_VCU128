#------------------------------------------------------------------------------
# id_rom.tcl  --  program the build-identification ROM and make release files
#                 (TP4_1CHIP_CRUNCHED_VCU128 version)
#
# Usage, in the Vivado Tcl console with the project open:
#
#   source scripts/id_rom.tcl
#   tp4_make_release -gw_num 1 -sw_variant a \
#       -elf /home/.../TP4_FPGA_software/TP4_service/build/TP4_raw.elf
#
# If impl_1 is not complete and up to date, add -build 1 to run synthesis and
# implementation first (otherwise the script stops and says so).
#
# This opens impl_1, writes the ID block into the id_rom_AXI BRAM, then
# write_bitstream -> updatemem (merges the MicroBlaze ELF) -> write_cfgmem,
# leaving <name>.bit, <name>.mcs, <name>.prm and <name>_id.txt in
#   <project>.configfiles/<name>/      e.g. TP4_1CHIP_CRUNCHED_01a/
#
# The features byte is set from the block design: bit 0 (crunched data path)
# is set if it contains the Sequent AXIS_CENTROIDER IP.  The software reads
# this bit at boot to decide whether to use the gain/offset LUTs and the
# centroider.
#
# This design has no WHICH_HW parameter, so the hardware ID comes from -board.
#
# Options of tp4_make_release (defaults in brackets):
#   -gw_num      gateware compile number, 0-65535                  (required)
#   -elf         MicroBlaze ELF to merge into the bitstream         (required)
#   -sw_variant  software variant letter, e.g. a                    [none]
#   -board       hardware ID: 0 = Single ETU, 1 = TP4_COMPACT       [0]
#   -hw_rev      hardware revision, 0-255                           [0]
#   -label       up to 32 ASCII characters                          [<name>]
#   -name        output file base name       [TP4_1CHIP_CRUNCHED_<NN><variant>]
#   -out_dir     output folder                     [<project>.configfiles/<name>]
#   -sw_repo     software git repo                 [the repo holding the ELF]
#   -run         implementation run                [impl_1]
#   -build       1 = run synthesis/implementation first if needed  [0]
#   -jobs        parallel jobs for -build                          [8]
#   -proc        MicroBlaze cell for updatemem     [design_1_i/microblaze_riscv_0]
#   -flash_size  write_cfgmem -size, MB            [2048]
#   -flash_if    write_cfgmem -interface           [SPIx4]
#
# Lower-level procs, if you want to do the steps by hand:
#   id_rom::build_bytes ...   -> list of 64 byte values
#   id_rom::program $bytes    -> set the BRAM INIT_xx in the open design
#   id_rom::describe $bytes   -> readable text
#   id_rom::features          -> features byte for this block design
#
# ID block layout, version 1 (multi-byte fields are big-endian):
#   0x00  4  magic "TP4I"
#   0x04  1  layout version (1)
#   0x05  1  hardware ID (board type)
#   0x06  1  hardware revision
#   0x07  1  flags: bit 0 = gateware repo had uncommitted changes
#                   bit 1 = software repo had uncommitted changes
#   0x08  2  gateware compile number
#   0x0A  1  software variant letter (ASCII, 0 if none)
#   0x0B  1  gateware features: bit 0 = crunched data path (centroider present)
#   0x0C  4  build time, Unix seconds (UTC)
#   0x10  4  gateware git commit (first 8 hex digits)
#   0x14  4  software git commit (first 8 hex digits)
#   0x18  8  reserved (0)
#   0x20 32  ASCII label, NUL padded
# Keep this table in step with the manual and with TP4_main.h.
#------------------------------------------------------------------------------

namespace eval id_rom {
    variable ROM_BYTES      64
    variable LAYOUT_VERSION 1
    variable MAGIC          "TP4I"
    # Instance name of the RAMB36E2 in id_rom_AXI.v
    variable BRAM_NAME      "id_rom_bram"
    # Features byte (offset 0x0B) bits
    variable FEAT_CRUNCHED  0x01
    # IP whose presence means the crunched data path is built in
    variable CENTROIDER_VLNV_PATTERN "*:AXIS_CENTROIDER:*"
}

# Return {commit32 dirty} for a git working tree, or {0 0} if it isn't one.
# The dirty test ignores untracked files.
proc id_rom::git_info {path} {
    if {$path eq "" || ![file exists $path]} { return {0 0} }
    if {[file isfile $path]} { set path [file dirname $path] }
    if {[catch {exec git -C $path rev-parse HEAD 2>@1} hash]} {
        puts "id_rom: WARNING: $path is not in a git repo, commit recorded as 0"
        return {0 0}
    }
    set commit [scan [string range [string trim $hash] 0 7] %x]
    set dirty 0
    if {![catch {exec git -C $path status --porcelain --untracked-files=no 2>@1} st]} {
        set dirty [expr {[string trim $st] ne ""}]
    }
    return [list $commit $dirty]
}

# Check that value is an integer in lo..hi; return it.
proc id_rom::check_int {name value lo hi} {
    if {![string is integer -strict $value] || $value < $lo || $value > $hi} {
        error "id_rom: $name must be an integer $lo-$hi, got '$value'"
    }
    return $value
}

# Build the 64-byte ID block.  Returns a list of byte values.
# Options: -gw_num -sw_variant -board -hw_rev -features -label -gw_repo
#          -sw_repo -timestamp
proc id_rom::build_bytes {args} {
    variable ROM_BYTES
    variable LAYOUT_VERSION
    variable MAGIC
    array set o {-gw_num "" -sw_variant "" -board 0 -hw_rev 0 -features 0 -label ""
                 -gw_repo "" -sw_repo "" -timestamp ""}
    foreach {k v} $args {
        if {![info exists o($k)]} { error "id_rom::build_bytes: unknown option $k" }
        set o($k) $v
    }
    set gw_num   [check_int -gw_num   $o(-gw_num)   0 65535]
    set board    [check_int -board    $o(-board)    0 255]
    set hw_rev   [check_int -hw_rev   $o(-hw_rev)   0 255]
    set features [check_int -features $o(-features) 0 255]
    if {[string length $o(-sw_variant)] > 1} {
        error "id_rom: -sw_variant must be a single character"
    }
    if {![string is ascii $o(-label)] || [string length $o(-label)] > 32} {
        error "id_rom: -label must be at most 32 ASCII characters"
    }
    set ts $o(-timestamp)
    if {$ts eq ""} { set ts [clock seconds] }

    lassign [git_info $o(-gw_repo)] gw_commit gw_dirty
    lassign [git_info $o(-sw_repo)] sw_commit sw_dirty
    set flags [expr {($gw_dirty ? 1 : 0) | ($sw_dirty ? 2 : 0)}]

    # a = NUL-padded string, c = byte, S = 16-bit BE, I = 32-bit BE, x = NUL
    set blob [binary format "a4cccc Sa1c III x8 a32" \
                  $MAGIC $LAYOUT_VERSION $board $hw_rev $flags \
                  $gw_num $o(-sw_variant) $features \
                  $ts $gw_commit $sw_commit \
                  $o(-label)]
    if {[string length $blob] != $ROM_BYTES} {
        error "id_rom: internal error, block is [string length $blob] bytes"
    }
    binary scan $blob cu* bytes
    return $bytes
}

# Map a byte list onto RAMB36E2 INIT_xx properties for the 1024 x 32 layout.
# Word k holds bytes 4k..4k+3, byte 4k in bits [7:0].  INIT_nn holds words
# 8nn..8nn+7, word 8nn in its least significant 32 bits.
# Returns a flat list {INIT_00 256'h... INIT_01 256'h... ...}.
proc id_rom::init_props {bytes} {
    while {[llength $bytes] % 32} { lappend bytes 0 }
    set props {}
    for {set n 0} {$n < [llength $bytes] / 32} {incr n} {
        set hex ""
        for {set slot 7} {$slot >= 0} {incr slot -1} {
            set base [expr {32 * $n + 4 * $slot}]
            set word 0
            for {set i 3} {$i >= 0} {incr i -1} {
                set word [expr {($word << 8) | [lindex $bytes [expr {$base + $i}]]}]
            }
            append hex [format %08X $word]
        }
        lappend props [format INIT_%02X $n] "256'h$hex"
    }
    return $props
}

# Find the ID ROM BRAM in the open (implemented) design.
proc id_rom::find_cell {} {
    variable BRAM_NAME
    set cells [get_cells -hierarchical -quiet \
                   -filter "PRIMITIVE_TYPE =~ BLOCKRAM.BRAM.* && NAME =~ *$BRAM_NAME"]
    if {[llength $cells] != 1} {
        if {[llength $cells] == 0} {
            error "id_rom: no BRAM named *$BRAM_NAME in the open design ([current_design]).\
                   Is id_rom_AXI in the block design, and was implementation re-run\
                   after adding it?"
        }
        error "id_rom: expected one BRAM named *$BRAM_NAME, found [llength $cells]: $cells"
    }
    return $cells
}

# Write the ID block into the BRAM of the open design and read it back.
proc id_rom::program {bytes} {
    set cell [find_cell]
    foreach {prop value} [init_props $bytes] {
        set_property $prop $value $cell
        set got [get_property $prop $cell]
        # Vivado reports the value as 256'h... ; compare the hex digits only
        if {[string toupper [lindex [split $got h] end]] ne [lindex [split $value h] end]} {
            error "id_rom: $prop readback mismatch on $cell: wrote $value, read $got"
        }
    }
    puts "id_rom: programmed [llength $bytes] bytes into $cell"
}

# Readable description of an ID block.
proc id_rom::describe {bytes} {
    variable FEAT_CRUNCHED
    set blob [binary format cu* $bytes]
    binary scan $blob "a4cucucucuSua1cuIuIuIu x8 a32" \
        magic ver board hw_rev flags gw_num variant features ts gw_commit sw_commit label
    set boards {0 "Single_ETU" 1 "TP4_COMPACT"}
    set bname [expr {[dict exists $boards $board] ? [dict get $boards $board] : "unknown"}]
    set variant [string trimright $variant "\0"]
    set label   [string trimright $label "\0"]
    set fnames {}
    if {$features & $FEAT_CRUNCHED} { lappend fnames "crunched" }
    if {$features & ~$FEAT_CRUNCHED & 0xFF} { lappend fnames "unknown bits" }
    if {$fnames eq ""} { set fnames "none" }
    set t {}
    lappend t "magic          : $magic"
    lappend t "layout version : $ver"
    lappend t "hardware ID    : $board ($bname)"
    lappend t "hardware rev   : $hw_rev"
    lappend t [format "features       : 0x%02X (%s)" $features [join $fnames ", "]]
    lappend t "gateware       : $gw_num$variant (compile $gw_num, software variant '$variant')"
    lappend t "build time     : $ts ([clock format $ts -gmt 1 -format {%Y-%m-%d %H:%M:%S UTC}])"
    lappend t [format "gateware commit: %08x%s" $gw_commit [expr {$flags & 1 ? " (uncommitted changes)" : ""}]]
    lappend t [format "software commit: %08x%s" $sw_commit [expr {$flags & 2 ? " (uncommitted changes)" : ""}]]
    lappend t "label          : $label"
    lappend t "bytes          :"
    for {set i 0} {$i < [llength $bytes]} {incr i 16} {
        set line [format "  %02X:" $i]
        foreach b [lrange $bytes $i [expr {$i + 15}]] { append line [format " %02X" $b] }
        lappend t $line
    }
    return [join $t "\n"]
}

# Return the features byte for the block design: bit 0 set if it contains the
# AXIS_CENTROIDER IP.  First looks at the IP objects (no need to open the BD);
# falls back to opening the block design and looking at its cells.
proc id_rom::features {} {
    variable FEAT_CRUNCHED
    variable CENTROIDER_VLNV_PATTERN
    set found [get_ips -all -quiet -filter "IPDEF =~ $CENTROIDER_VLNV_PATTERN"]
    if {[llength $found] == 0} {
        foreach bd [get_files -quiet -filter {FILE_TYPE == "Block Designs"}] {
            if {[llength [get_bd_designs -quiet [file rootname [file tail $bd]]]] == 0} {
                open_bd_design $bd
            }
        }
        set found [get_bd_cells -hierarchical -quiet \
                       -filter "VLNV =~ $CENTROIDER_VLNV_PATTERN"]
    }
    if {[llength $found] > 0} {
        puts "id_rom: centroider found ([join $found {, }]): crunched data path"
        return $FEAT_CRUNCHED
    }
    puts "id_rom: no AXIS_CENTROIDER in the block design: not crunched"
    return 0
}

# Make sure the implementation run is complete and up to date.  With build
# set, launch whatever is missing; otherwise stop with an explanation.
proc id_rom::check_run {run build jobs} {
    set r [get_runs $run]
    set done  [expr {[get_property PROGRESS $r] eq "100%" &&
                     ![string match "*ERROR*" [get_property STATUS $r]]}]
    set stale [get_property NEEDS_REFRESH $r]
    if {$done && !$stale} { return }
    set why [expr {$done ? "out of date" : "not complete ([get_property STATUS $r])"}]
    if {!$build} {
        error "id_rom: $run is $why.  Re-run implementation, or add -build 1."
    }
    puts "id_rom: $run is $why; running synthesis and implementation"
    # An older copy of the implemented design may be open: close it
    foreach d [get_designs -quiet $run] { current_design $d; close_design }
    # launch_runs also re-runs synth_1 (and the OOC IP runs) if they are stale
    reset_run $run
    launch_runs $run -jobs $jobs
    wait_on_run $run
    if {[get_property PROGRESS $r] ne "100%"} {
        error "id_rom: $run failed: [get_property STATUS $r]"
    }
}

# Run an external program; print its output; error if it fails.
proc id_rom::run_exe {args} {
    puts "id_rom: running [join $args]"
    set rc [catch {exec {*}$args 2>@1} out opts]
    puts $out
    # stderr is merged into out, so rc != 0 means a non-zero exit or no program
    if {$rc} {
        error "id_rom: [file tail [lindex $args 0]] failed ([dict get $opts -errorcode])"
    }
}

# Program the ID ROM in an implemented design and make the .bit and .mcs files.
proc tp4_make_release {args} {
    array set o {-gw_num "" -sw_variant "" -board 0 -hw_rev 0 -label "" -elf ""
                 -name "" -out_dir "" -sw_repo "" -run impl_1 -build 0 -jobs 8
                 -proc design_1_i/microblaze_riscv_0 -flash_size 2048 -flash_if SPIx4}
    foreach {k v} $args {
        if {![info exists o($k)]} { error "tp4_make_release: unknown option $k" }
        set o($k) $v
    }
    if {$o(-gw_num) eq ""} { error "tp4_make_release: -gw_num is required" }
    if {$o(-elf) eq "" || ![file isfile $o(-elf)]} {
        error "tp4_make_release: -elf must name an existing ELF file, got '$o(-elf)'"
    }
    set elf [file normalize $o(-elf)]

    # Features byte from the block design (centroider present = crunched)
    set features [id_rom::features]

    id_rom::check_run $o(-run) $o(-build) $o(-jobs)

    set proj_dir  [get_property DIRECTORY [current_project]]
    set proj_name [get_property NAME [current_project]]
    set name $o(-name)
    if {$name eq ""} {
        set name [format "TP4_1CHIP_CRUNCHED_%02d%s" $o(-gw_num) $o(-sw_variant)]
    }
    set out_dir $o(-out_dir)
    if {$out_dir eq ""} { set out_dir [file join $proj_dir $proj_name.configfiles $name] }
    set out_dir [file normalize $out_dir]
    file mkdir $out_dir
    set label   [expr {$o(-label) eq "" ? $name : $o(-label)}]
    set sw_repo [expr {$o(-sw_repo) eq "" ? $elf : $o(-sw_repo)}]

    set bytes [id_rom::build_bytes -gw_num $o(-gw_num) -sw_variant $o(-sw_variant) \
                   -board $o(-board) -hw_rev $o(-hw_rev) -features $features \
                   -label $label -gw_repo $proj_dir -sw_repo $sw_repo]

    # Open the implemented design (or make it current if already open)
    if {[lsearch -exact [get_designs -quiet] $o(-run)] < 0} {
        open_run $o(-run)
    } else {
        current_design $o(-run)
    }
    id_rom::program $bytes

    set hw_bit  [file join $out_dir ${name}_no_elf.bit]
    set mmi     [file join $out_dir ${name}.mmi]
    set bit     [file join $out_dir ${name}.bit]
    set mcs     [file join $out_dir ${name}.mcs]

    write_bitstream -force $hw_bit
    write_mem_info  -force $mmi
    id_rom::run_exe [file join $::env(XILINX_VIVADO) bin updatemem] \
        -meminfo $mmi -data $elf -proc $o(-proc) -bit $hw_bit -out $bit -force
    write_cfgmem -force -format mcs -size $o(-flash_size) -interface $o(-flash_if) \
        -loadbit "up 0x00000000 $bit" -file $mcs
    file delete -force $hw_bit $mmi

    set desc [id_rom::describe $bytes]
    set fh [open [file join $out_dir ${name}_id.txt] w]
    puts $fh "$name  (ELF: $elf)"
    puts $fh $desc
    close $fh
    puts "\n$desc\n"
    puts "tp4_make_release: wrote $bit"
    puts "tp4_make_release: wrote $mcs"
}
