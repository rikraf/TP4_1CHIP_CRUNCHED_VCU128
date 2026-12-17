`timescale 1 ns / 1 ps
//------------------------------------------------------------------------------
// id_rom_AXI
//
// Read-only AXI4-Lite identification ROM.
//
// One RAMB36E2, configured 1024 x 32, holds the build identification block
// (gateware/software version, hardware ID, git commits, build time ...).
// Only the first 64 bytes are used at present; the AXI window is 4 KB.
//
// The ROM contents are NOT set here.  They are all zero in the source and are
// written into the implemented design by scripts/id_rom.tcl (proc
// id_rom_program), just before write_bitstream, so the ID can be changed
// without re-running synthesis or implementation.
//
// The tcl script finds the BRAM by its instance name, "id_rom_bram", so do
// not rename the instance.  DONT_TOUCH stops synthesis from optimising the
// (all zero) ROM away or folding it into constants.
//
// Byte order: byte address 4k+i of the ROM is bits [8i+7:8i] of word k, so a
// little-endian 32-bit read from the MicroBlaze returns the bytes in order.
//
// Writes are accepted and ignored (OKAY response).
// Read latency: ARVALID -> RVALID is 3 clocks.
//------------------------------------------------------------------------------

  module id_rom_AXI #
  (
    parameter integer C_S_AXI_DATA_WIDTH  = 32,
    parameter integer C_S_AXI_ADDR_WIDTH  = 12
  )
  (
    input wire  S_AXI_ACLK,
    input wire  S_AXI_ARESETN,
    input wire [C_S_AXI_ADDR_WIDTH-1 : 0] S_AXI_AWADDR,
    input wire [2 : 0] S_AXI_AWPROT,
    input wire  S_AXI_AWVALID,
    output wire  S_AXI_AWREADY,
    input wire [C_S_AXI_DATA_WIDTH-1 : 0] S_AXI_WDATA,
    input wire [(C_S_AXI_DATA_WIDTH/8)-1 : 0] S_AXI_WSTRB,
    input wire  S_AXI_WVALID,
    output wire  S_AXI_WREADY,
    output wire [1 : 0] S_AXI_BRESP,
    output wire  S_AXI_BVALID,
    input wire  S_AXI_BREADY,
    input wire [C_S_AXI_ADDR_WIDTH-1 : 0] S_AXI_ARADDR,
    input wire [2 : 0] S_AXI_ARPROT,
    input wire  S_AXI_ARVALID,
    output wire  S_AXI_ARREADY,
    output wire [C_S_AXI_DATA_WIDTH-1 : 0] S_AXI_RDATA,
    output wire [1 : 0] S_AXI_RRESP,
    output wire  S_AXI_RVALID,
    input wire  S_AXI_RREADY
  );

  //----------------------------------------------------------------------------
  // Write channel: accept address and data together, ignore them, reply OKAY
  //----------------------------------------------------------------------------
  reg axi_awready;
  reg axi_bvalid;

  always @( posedge S_AXI_ACLK )
  begin
    if ( S_AXI_ARESETN == 1'b0 )
      begin
        axi_awready <= 1'b0;
        axi_bvalid  <= 1'b0;
      end
    else
      begin
        axi_awready <= ~axi_awready && ~axi_bvalid && S_AXI_AWVALID && S_AXI_WVALID;
        if (axi_awready)
          axi_bvalid <= 1'b1;
        else if (axi_bvalid && S_AXI_BREADY)
          axi_bvalid <= 1'b0;
      end
  end

  assign S_AXI_AWREADY = axi_awready;
  assign S_AXI_WREADY  = axi_awready;
  assign S_AXI_BVALID  = axi_bvalid;
  assign S_AXI_BRESP   = 2'b00;

  //----------------------------------------------------------------------------
  // Read channel
  //   clk 0: ARVALID seen, ARREADY asserted
  //   clk 1: handshake; the BRAM latches the address (enable = handshake)
  //   clk 2: BRAM data out is valid -> RVALID
  // The BRAM output holds until the next read, which cannot start until the
  // master has taken RDATA.
  //----------------------------------------------------------------------------
  reg  axi_arready;
  reg  rd_pending;
  reg  axi_rvalid;
  wire ar_handshake = axi_arready & S_AXI_ARVALID;

  always @( posedge S_AXI_ACLK )
  begin
    if ( S_AXI_ARESETN == 1'b0 )
      begin
        axi_arready <= 1'b0;
        rd_pending  <= 1'b0;
        axi_rvalid  <= 1'b0;
      end
    else
      begin
        axi_arready <= ~axi_arready && ~rd_pending && ~axi_rvalid && S_AXI_ARVALID;
        rd_pending  <= ar_handshake;
        if (rd_pending)
          axi_rvalid <= 1'b1;
        else if (axi_rvalid && S_AXI_RREADY)
          axi_rvalid <= 1'b0;
      end
  end

  wire [31:0] rom_dout;

  assign S_AXI_ARREADY = axi_arready;
  assign S_AXI_RVALID  = axi_rvalid;
  assign S_AXI_RRESP   = 2'b00;
  assign S_AXI_RDATA   = rom_dout;

  // In x36 mode the RAMB36E2 word address is ADDRARDADDR[14:5]
  wire [9:0]  word_addr = S_AXI_ARADDR[11:2];

  //----------------------------------------------------------------------------
  // The ROM.  Contents are set after implementation by scripts/id_rom.tcl.
  //----------------------------------------------------------------------------
  (* DONT_TOUCH = "TRUE" *)
  RAMB36E2 #(
    .CLOCK_DOMAINS       ("COMMON"),
    .DOA_REG             (0),
    .DOB_REG             (0),
    .READ_WIDTH_A        (36),
    .WRITE_WIDTH_A       (36),
    .READ_WIDTH_B        (36),
    .WRITE_WIDTH_B       (36),
    .WRITE_MODE_A        ("NO_CHANGE"),
    .WRITE_MODE_B        ("NO_CHANGE"),
    .SIM_COLLISION_CHECK ("NONE")
  ) id_rom_bram (
    // Port A: read only
    .CLKARDCLK      (S_AXI_ACLK),
    .ENARDEN        (ar_handshake),
    .ADDRARDADDR    ({word_addr, 5'b0}),
    .DOUTADOUT      (rom_dout),
    .DOUTPADOUTP    (),
    .DINADIN        (32'b0),
    .DINPADINP      (4'b0),
    .WEA            (4'b0),
    .REGCEAREGCE    (1'b0),
    .RSTRAMARSTRAM  (1'b0),
    .RSTREGARSTREG  (1'b0),
    .ADDRENA        (1'b1),
    // Port B: unused
    .CLKBWRCLK      (S_AXI_ACLK),
    .ENBWREN        (1'b0),
    .ADDRBWRADDR    (15'b0),
    .DOUTBDOUT      (),
    .DOUTPBDOUTP    (),
    .DINBDIN        (32'b0),
    .DINPBDINP      (4'b0),
    .WEBWE          (8'b0),
    .REGCEB         (1'b0),
    .RSTRAMB        (1'b0),
    .RSTREGB        (1'b0),
    .ADDRENB        (1'b1),
    // Cascade, ECC, sleep: unused
    .CASDIMUXA      (1'b0),
    .CASDIMUXB      (1'b0),
    .CASDINA        (32'b0),
    .CASDINB        (32'b0),
    .CASDINPA       (4'b0),
    .CASDINPB       (4'b0),
    .CASDOMUXA      (1'b0),
    .CASDOMUXB      (1'b0),
    .CASDOMUXEN_A   (1'b1),
    .CASDOMUXEN_B   (1'b1),
    .CASINDBITERR   (1'b0),
    .CASINSBITERR   (1'b0),
    .CASOREGIMUXA   (1'b0),
    .CASOREGIMUXB   (1'b0),
    .CASOREGIMUXEN_A(1'b1),
    .CASOREGIMUXEN_B(1'b1),
    .CASDOUTA       (),
    .CASDOUTB       (),
    .CASDOUTPA      (),
    .CASDOUTPB      (),
    .CASOUTDBITERR  (),
    .CASOUTSBITERR  (),
    .ECCPIPECE      (1'b0),
    .INJECTDBITERR  (1'b0),
    .INJECTSBITERR  (1'b0),
    .DBITERR        (),
    .SBITERR        (),
    .ECCPARITY      (),
    .RDADDRECC      (),
    .SLEEP          (1'b0)
  );

  endmodule
