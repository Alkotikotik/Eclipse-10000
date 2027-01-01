module ATOM (
    //ATOM - Assembly of Threads, Operands and Memory
    //Bro's cooking with those names
    //Dudee its actually 350MHz i was expecting it to fail, but no SAM is the
    //limiter, so i gotta optimize it and im golden
    //Ull see what ATOM is in a second
    input logic clk,
    input logic rst_n,

    input  logic [0:0]  MM_KURV_new,
    input  logic [71:0] MM_KURV_data [0:1],
    input  logic [23:0] MM_KURV_CONF,

    input  logic [0:0]  MM_UNIF_new,
    input  logic [4:0]  MM_UNIF_addr,
    input  logic [31:0] MM_UNIF_data,

    input  logic [0:0]  MM_CODE_new,
    input  logic [25:0] MM_CODE_data,

    input  logic [0:0]  MM_new_lch,
    input  logic [22:0] MM_PC_lch,
    input  logic [31:0] MM_ln,
    input  logic [15:0] MM_lch_msk,

    input  logic [0:0]  MM_DC_clr,
    input  logic [4:0]  MM_ARNA_size,

    output logic [0:0]  MM_lch_awck,
    output logic [0:0]  MM_SAM_chillin,

    input  logic [0:0]  UC_rdy,
    output logic [25:0] cyc_line,
    output logic [0:0]  COAL_vld,
    output logic [15:0] COAL_lmsk,
    output logic [15:0] COAL_we,
    output logic [33:0] COAL_data   [0:15],
    output logic [3:0]  COAL_addrlo [0:15],
    output logic [0:0]  COAL_last,
    output logic [2:0]  COAL_op,
    output logic [4:0]  COAL_PACK,
    output logic [5:0]  COAL_rd,
    output logic [1:0]  COAL_slot,
    output logic [1:0]  COAL_memsz,

    IC_PORT.client IC_UC,
    DC_PORT.client DC_UC
);

    //such a weird feeling writing this all
    logic [22:0] PC;
    logic [4:0]  PACK_PC;
    logic [0:0]  fetch_vld;

    logic [31:0] ras [0:15];
    logic [12:0] imm13;
    logic [15:0] mem_msk;
    logic [2:0]  mem_op;
    logic [33:0] mem_data [0:15];
    logic [4:0]  mem_PACK;
    logic [5:0]  mem_rd;
    logic [1:0]  mem_slot;
    logic [0:0]  new_mem;
    logic [1:0]  mem_size;

    logic [0:0]  Q_Q_full;
    logic [0:0]  bad_stack, bad_heap;
    logic [25:0] SCAGA0_line;
    logic [0:0]  coal_scaga1_isDC;
    logic [1:0]  SCAGA1_beat;
    logic [0:0]  beat_more;
    logic [0:0]  GA_vld;
    logic [15:0] GA_lmsk;
    logic [33:0] GA_data [0:15];
    logic [0:0]  GA_last;
    logic [5:0]  GA_row;
    logic [4:0]  GA_PACK;
    logic [5:0]  GA_rd;
    logic [1:0]  GA_slot;
    logic [4:0]  DLY2_PACK;
    logic [1:0]  DLY2_slot;

    logic [31:0] DC_out [0:15];
    logic [0:0]  DC_miss;
    logic [0:0]  DC_awck, dc_scaga1_awck;
    logic [4:0]  DC_ms;
    logic [0:0]  SCAGA1_rply, dc_scaga1_rply;
    logic [4:0]  SCAGA1_slot;
    logic [4:0]  RPLY_slot;

    logic [0:0]  ARNA_awck;
    logic [33:0] ARNA_rdata [0:15];

    logic [4:0]  PACK_IC;
    logic [31:0] IC_wake;
    logic [31:0] IC_instr;
    logic [0:0]  IC_hit;

    SAM ma_man (
        .clk(clk),
        .rst_n(rst_n),

        .PC(PC),
        .PACK_PC(PACK_PC),
        .fetch_vld(fetch_vld),
        .PACK_IC(PACK_IC),
        .IC_wake(IC_wake),
        .IC_instr(IC_instr),
        .IC_hit(IC_hit),

        .KURV_new(MM_KURV_new),
        .KURV_data(MM_KURV_data),
        .KURV_CONF(MM_KURV_CONF),

        .UNIF_new(MM_UNIF_new),
        .UNIF_addr(MM_UNIF_addr),
        .UNIF_data(MM_UNIF_data),

        .new_lch(MM_new_lch),
        .PC_lch(MM_PC_lch),
        .ln(MM_ln),
        .lch_msk(MM_lch_msk),

        .ras(ras),
        .imm13(imm13),
        .mem_msk(mem_msk),
        .mem_op(mem_op),
        .mem_data(mem_data),

        .mem_PACK(mem_PACK),
        .mem_rd(mem_rd),
        .mem_slot(mem_slot),
        .new_mem(new_mem),
        .mem_size(mem_size),

        .Q_Q_full(Q_Q_full),
        .bad_stack(bad_stack),
        .bad_heap(bad_heap),

        .GA_vld(GA_vld),
        .GA_lmsk(GA_lmsk),
        .GA_data(GA_data),
        .GA_last(GA_last),
        .GA_row(GA_row),
        .GA_PACK(GA_PACK),
        .GA_rd(GA_rd),
        .GA_slot(GA_slot),

        .DLY2_PACK(DLY2_PACK),
        .DLY2_slot(DLY2_slot),

        .lch_awck(MM_lch_awck),
        .SAM_chillin(MM_SAM_chillin)
    );

    COAL coke (
        .clk(clk),
        .rst_n(rst_n),

        .ras(ras),
        .imm13(imm13),
        .mem_msk(mem_msk),
        .mem_op(mem_op),
        .mem_data(mem_data),

        .mem_PACK(mem_PACK),
        .mem_rd(mem_rd),
        .mem_slot(mem_slot),
        .new_mem(new_mem),
        .mem_size(mem_size),

        .Q_Q_full(Q_Q_full),
        .bad_stack(bad_stack),
        .bad_heap(bad_heap),

        .UC_rdy(UC_rdy),

        .cyc_line(cyc_line),
        .COAL_vld(COAL_vld),
        .COAL_lmsk(COAL_lmsk),
        .COAL_we(COAL_we),
        .COAL_data(COAL_data),
        .COAL_addrlo(COAL_addrlo),
        .COAL_last(COAL_last),
        .COAL_op(COAL_op),
        .COAL_PACK(COAL_PACK),
        .COAL_rd(COAL_rd),
        .COAL_slot(COAL_slot),
        .COAL_memsz(COAL_memsz),

        .ARNA_awck(ARNA_awck),
        .ARNA_size(MM_ARNA_size),
        .ARNA_rdata(ARNA_rdata),

        .SCAGA0_line(SCAGA0_line),
        .coal_scaga1_isDC(coal_scaga1_isDC),
        .SCAGA1_beat(SCAGA1_beat),
        .beat_more(beat_more),
        .DC_awck(DC_awck),
        .dc_scaga1_awck(dc_scaga1_awck),
        .DC_miss(DC_miss),

        .SCAGA1_rply(SCAGA1_rply),
        .dc_scaga1_rply(dc_scaga1_rply),
        .SCAGA1_slot(SCAGA1_slot),
        .RPLY_slot(RPLY_slot),
        .DC_ms(DC_ms),
        .DC_out(DC_out),

        .GA_vld(GA_vld),
        .GA_lmsk(GA_lmsk),
        .GA_data(GA_data),
        .GA_last(GA_last),
        .GA_row(GA_row),
        .GA_PACK(GA_PACK),
        .GA_rd(GA_rd),
        .GA_slot(GA_slot),

        .DLY2_PACK(DLY2_PACK),
        .DLY2_slot(DLY2_slot)
    );

    DC marvel (
        .clk(clk),
        .rst_n(rst_n),

        .cyc_line(cyc_line),
        .SCAGA0_line(SCAGA0_line),
        .coal_scaga1_isDC(coal_scaga1_isDC),
        .SCAGA1_beat(SCAGA1_beat),
        .beat_more(beat_more),

        .DC_out(DC_out),
        .DC_miss(DC_miss),
        .DC_awck(DC_awck),
        .dc_scaga1_awck(dc_scaga1_awck),
        .DC_ms(DC_ms),
        .SCAGA1_rply(SCAGA1_rply),
        .dc_scaga1_rply(dc_scaga1_rply),
        .SCAGA1_slot(SCAGA1_slot),
        .RPLY_slot(RPLY_slot),

        .DC_clr(MM_DC_clr),

        .UC(DC_UC)
    );

    ARNA arena (
        .clk(clk),

        .ARNA_awck(ARNA_awck),
        .ARNA_rdata(ARNA_rdata),

        .cyc_line(cyc_line[8:0]),
        .COAL_vld(COAL_vld),
        .COAL_we(COAL_we),
        .COAL_data(COAL_data),
        .COAL_addrlo(COAL_addrlo),
        .COAL_op(COAL_op[1:0]),
        .COAL_PACK(COAL_PACK),
        .SCAGA1_beat(SCAGA1_beat)
    );

    IC i_do (
        .clk(clk),
        .rst_n(rst_n),

        .CODE_new(MM_CODE_new),
        .CODE_data(MM_CODE_data),

        .PC(PC),
        .PACK_PC(PACK_PC),
        .fetch_vld(fetch_vld),
        .PACK_IC(PACK_IC),
        .IC_wake(IC_wake),
        .IC_instr(IC_instr),
        .IC_hit(IC_hit),

        .UC(IC_UC)
    );
endmodule
