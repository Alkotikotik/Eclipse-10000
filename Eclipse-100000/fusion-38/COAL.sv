module COAL (
    //COAL - Combines Overlapping Addresses of Lanes aka Coalescer
    //Coalescer that takes addresses from 12 lanes and produces row numberf
    //from them, the pipeline looks like that
    //               [- DC
    //SAM -> COAL -> [- ARNA
    //               [- UC/PCIe (more on UC later)
    //Also i really love coal, i remember buying 40kg bag of coke, which also
    //a funny story, i saw a thumbnail of someone making coke forge and i was
    //like holy shit. Then i watched a video and there was no coke there, only
    //coal lmao. Anyways i bought those 40kg of coke and i was fueling my
    //forge with it and dude it was a disaster, first of all it needed like
    //1000C to start burning so i had to use regular charcoal too, and second
    //it was like fully contaminated with sulfur and other nasty stuff, it
    //smelled horrible and it was horrible to breath it so i tried not to do it.
    //Anyways inputs
    input logic clk,
    input logic rst_n,

    //remember that store/loads are ra + imm14, imma add them here
    input logic [31:0] ras [0:11],
    input logic [13:0] imm14,
    input logic [11:0] mem_msk,
    input logic [2:0]  mem_op, //(W/R)ARNA/DC/UC/PCIe
    input logic [31:0] mem_data [0:11], //for stores

    input logic [4:0]  mem_PACK,
    input logic [5:0]  mem_rd,
    input logic [1:0]  mem_slot, //thats for dep shenanigans, btw i might expand dep to 4 later
    input logic [0:0]  new_mem,

    //to SAM
    output logic [11:0] served, //whether served to line or not yet
    output logic Q_Q_full,

    //from whatever
    input logic COAL_awck,

    //to whatever
    output logic [25:0] cyc_line,    //outputs one line per cycle
    output logic [0:0]  COAL_vld,
    output logic [11:0] COAL_lmsk, //lane mask
    output logic [3:0]  COAL_addrlo [0:11],
    output logic [0:0]  COAL_last, //GEN_done sequential
    output logic [2:0]  COAL_op,  //through Q
    output logic [31:0] COAL_data   [0:11], //through Q too
    output logic [4:0]  COAL_PACK,
    output logic [5:0]  COAL_rd,
    output logic [1:0]  COAL_slot
);

    //=> ADDR (Adder of Addresses) <=//
    //peak name honestly
    logic [11:0][31:0] ADDR_addr;
    always_ff @(posedge clk) begin : ADDR
        if (new_mem) begin
            for (int a = 0; a < 12; a++) begin
                ADDR_addr[a] <= ras[a] + {{18{imm14[13]}}, imm14};
            end
        end
    end : ADDR

    logic ADDR_new;
    logic [11:0] ADDR_msk;
    logic [15:0] ADDR_tag;
    logic [11:0][31:0] ADDR_data;
    always_ff @(posedge clk) begin : ADDR_CRRY
        ADDR_new <= new_mem;
        ADDR_msk <= mem_msk;
        ADDR_tag <= {mem_op, mem_PACK, mem_rd, mem_slot};
        for (int i = 0; i < 12; i++) begin
            ADDR_data[i] <= mem_data[i];
        end
    end : ADDR_CRRY

    //=> Q (Queue) <=//
    //FIFO for reqs, since they can be issued faster than coal can handle them.
    //I chose depth 32 bc its simply minimum LUTRAM depth and it should be
    //plenty, maybe even overkill, but hey ill take it.
    (* ram_style = "distributed" *) logic [11:0][31:0] Q_Q [0:31]; //lowkey aura var name
    (* ram_style = "distributed" *) logic [11:0] Q_msk [0:31];
    (* ram_style = "distributed" *) logic [15:0] Q_tag [0:31];
    (* ram_style = "distributed" *) logic [11:0][31:0] Q_data [0:31];

    logic  GEN_done, Q_emp, Q_pop;
    logic  [5:0] Q_hQ, Q_tQ; //head and tail
    logic  OUT_take;

    always_comb begin : Q_Q_Q
        Q_emp = Q_hQ == Q_tQ;
        OUT_take = ~COAL_vld | COAL_awck;
        Q_pop = GEN_done & ~Q_emp & OUT_take;
    end : Q_Q_Q

    always_ff @(posedge clk) begin : Q_WR
        if (ADDR_new) begin
            Q_Q  [Q_hQ[4:0]]  <= ADDR_addr;
            Q_msk[Q_hQ[4:0]]  <= ADDR_msk;
            Q_tag[Q_hQ[4:0]]  <= ADDR_tag;
            Q_data[Q_hQ[4:0]] <= ADDR_data;
        end
    end : Q_WR

    always_ff @(posedge clk or negedge rst_n) begin : Q_PTR
        if (!rst_n) begin
            Q_hQ     <= 6'h0;
            Q_tQ     <= 6'h0;
            Q_Q_full <= 1'b0;
        end else begin
            Q_Q_full <= (Q_hQ - Q_tQ) >= 6'd22; //that always looks so weird
            if (ADDR_new) begin
                Q_hQ <= Q_hQ + 6'h1;
            end
            if (Q_pop) begin
                Q_tQ <= Q_tQ + 6'h1;
            end
        end
    end : Q_PTR

    //=> CMP (Compare) <=//
    //Compare all the addresses to potentially merge them
    //Also this is as symmetrical as age matrix is so i need to do only 66
    //comparisons instead of 144, ill still have 144 ffs bc why not
    logic [11:0][11:0] same; //1 if lane's i line is equal to lane's j line
    always_ff @(posedge clk) begin : CMP
        if (Q_pop) begin //i don't think it fits
            for (int i = 0; i < 12; i++) begin
                same[i][i] <= 1'b1;
                for (int j = i + 1; j < 12; j++) begin
                    same[i][j] <= (Q_Q[Q_tQ[4:0]][i][29:4] == Q_Q[Q_tQ[4:0]][j][29:4]);
                    same[j][i] <= (Q_Q[Q_tQ[4:0]][i][29:4] == Q_Q[Q_tQ[4:0]][j][29:4]);
                end
            end
        end
    end : CMP

    logic [11:0][31:0] CMP_addr, CMP_data;
    logic [15:0] CMP_tag;
    always_ff @(posedge clk) begin : CMP_CRRY
        if (Q_pop) begin
            CMP_addr <= Q_Q[Q_tQ[4:0]]; //does this work?
            CMP_data <= Q_data[Q_tQ[4:0]];
            CMP_tag  <= Q_tag [Q_tQ[4:0]];
        end
    end : CMP_CRRY

    logic CMP_vld;
    always_ff @(posedge clk or negedge rst_n) begin : CMP_RST
        if (!rst_n) begin
            CMP_vld <= 1'b0;
        end else if (Q_pop) begin
            CMP_vld <= 1'b1;
        end else if (GEN_done & OUT_take) begin
            CMP_vld <= 1'b0;
        end
    end : CMP_RST

    //=> GEN (Generate) <=//
    //Generate the final lines, lower are bias again and surely this isn't
    //And yeah this is the same hot pick i use like everywhere
    logic [11:0] waiting, pick, merged;
    logic [25:0] pick_line;
    always_comb begin : PICK_LANE
        waiting   = ~served;
        pick      = waiting & (~waiting + 12'h1);
        merged    = 12'h0;
        pick_line = 26'h0;
        for (int i = 0; i < 12; i++) begin
            merged    = merged    | (same[i] & {12{pick[i]}});
            pick_line = pick_line | (CMP_addr[i][29:4] & {26{pick[i]}});
        end
    end : PICK_LANE

    assign GEN_done = ~|(waiting & ~merged); //should go off immediately
    always_ff @(posedge clk or negedge rst_n) begin : GEN
        if (!rst_n) begin
            served <= 12'hFFF;
        end else begin
            if (OUT_take & |waiting) begin
                cyc_line <= pick_line;
            end
            if (Q_pop) begin
                served <= ~Q_msk[Q_tQ[4:0]]; //thats really nice
            end else if (OUT_take) begin
                served <= served | merged;
            end
        end
    end : GEN

    always_ff @(posedge clk or negedge rst_n) begin : OUT
        if (!rst_n) begin
            COAL_vld <= 1'b0;
        end else if (OUT_take) begin
            COAL_vld <= CMP_vld;
        end
    end : OUT

    always_ff @(posedge clk) begin : OUT_CRRY
        if (OUT_take) begin
            COAL_lmsk <= merged & waiting;
            COAL_last <= GEN_done;
            {COAL_op, COAL_PACK, COAL_rd, COAL_slot} <= CMP_tag;
            for (int i = 0; i < 12; i++) begin
                COAL_addrlo[i] <= CMP_addr[i][3:0];
                COAL_data  [i] <= CMP_data[i];
            end
        end
    end : OUT_CRRY

endmodule
