module ARNA (
    //ARNA - Arena
    //ARNA utilizes 60 LUTs 16BRAM18s and 0ffs on its own, and meets 2.5 target by
    //implementing 2 pipeline stages on any day.
    //A small(actually pretty big) BRAM space where software can freely write/read
    //anything. I chose name Arena bc its somewhat similar to mem arenas in C.
    //Like a scratchpad, you can spill or write or store anything here its
    //really cool. Like imagine storing some kind of array here. Actually its
    //essentially a bigass register, bigass 32KB register, wait a second its
    //a bigass 32KB fragmented register, hell yeah
    input logic clk,

    //to COAL
    output logic ARNA_awck,
    output logic [33:0] ARNA_rdata [0:15],

    //from COAL
    input logic [8:0]  cyc_line,
    input logic [0:0]  COAL_vld,
    input logic [15:0] COAL_we,
    input logic [33:0] COAL_data   [0:15],
    input logic [3:0]  COAL_addrlo [0:15],
    input logic [1:0]  COAL_op,
    input logic [4:0]  COAL_PACK,
    input logic [1:0]  SCAGA1_beat
);

    //So i had two main ideas:

    //- Fixed size slots, one slot is 32bit words * 32[PACKs], and at the
    //kernel launch the maximum stack size is chosen.
    //The stack is at the bottom and each individual PACK has its own part,
    //hence in the stack address is {COAL_addrlo[i], COAL_PACK}.
    //And whatever left at the top is shared, anyone can access it, its like a heap.
    //So its main drawback is that if only minority of PACKs need much more
    //space than others, honestly it just wasted alot of space. However any
    //part can be accessed freely, which is important i think, im actually
    //doing it blindly idk what would my kernels possibly need. Also its
    //a fixed size that simplifies things alot.

    //- A dynamic stack, each PACK can push to the top of the stack whatever
    //it wants along with its ptr. And they all can do it independently and
    //tile until the top, so its technically 32 small stacks on one bigass
    //stack, and its actually more of a linked list than a stack. And whatever
    //left at the top is heap, same thing. Main benefit is that it is much
    //more space efficient. However two main drawbacks, you can only access
    //top of each stack and software gotta manage the depth which might not be
    //a drawback idk.

    //So just decided to share my usual thought proccess when designing
    //anything. Anyways i decided to go with fixed one bc i believe PACKs
    //would be doing really similar job most of the times, and scatterred
    //access is important.

    //=> ADDR (Address) <=//
    //Cliche atp
    logic [8:0] row [0:15];
    always_comb begin
        //runs every cycle, dgaf about garbage
        for (int i = 0; i < 16; i++) begin
            if (COAL_op[0]) begin //one bit diff is all it takes, thats heap
                //so this is really nice, since heap grows from the top
                //addr is 8191 - addr which is just ~
                row[i] = ~cyc_line;
            end else begin //thats stack
                //for each respective lane its own part of the stack in
                //the PACK
                row[i] = {COAL_addrlo[i] | {2'b00, SCAGA1_beat & {2{~COAL_we[i]}}}, COAL_PACK};
            end
        end
    end
    //can't send straight to the COAL, wait can I?
    //I prolly would have multi-drives, its fine for now
    //Yeah i don't think i can, this is fine tho
    assign ARNA_awck = COAL_vld & ~COAL_op[1];

    //8BRAM36s so each lane can read independently
    //Initiating reads and writes straight up in the first cycle, bc inputs
    //are registered in COAL and initiating doesn't take too long nontheless.
    genvar bram;
    generate //i love these mem gen blocks
        for (bram = 0; bram < 16; bram++) begin : MEM //16 BRAM18s actually, for read ports ofc in SDP
            (* ram_style = "block" *) logic [33:0] ARNA_data [0:511];

            always_ff @(posedge clk) begin : ARNA_PORT
                if (COAL_we[bram] & COAL_vld & ~COAL_op[1]) begin
                    ARNA_data[row[bram]] <= COAL_data[bram];
                end
                BRAM0_dly[bram] <= ARNA_data[row[bram]];
            end : ARNA_PORT

            //ofc two delayed regs
            always_ff @(posedge clk) begin : ARNA_DREG
                ARNA_rdata[bram] <= BRAM0_dly[bram];
            end : ARNA_DREG
        end : MEM
    endgenerate

    //=> BRAM0 (BRAM 0) <=//
    //i just do it so i can fast search total amount of stages
    logic [33:0] BRAM0_dly [0:15];
endmodule
