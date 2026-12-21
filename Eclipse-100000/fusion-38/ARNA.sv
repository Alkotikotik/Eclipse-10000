module ARNA (
    //ARNA - Arena
    //A small(actually pretty big) BRAM space where software can freely write/read
    //anything. I chose name Arena bc its somewhat similar to mem arenas in C.
    //Like a scratchpad, you can spill or write or store anything here its
    //really cool. Like imagine storing some kind of array here. Actually its
    //essentially a bigass register, bigass 32KB register, wait a second its
    //a bigass 32KB fragmented register, hell yeah
    input logic clk,
    input logic rst_n,

    //to COAL
    output logic COAL_awck,

    //from COAL
    input logic [25:0] cyc_line,
    input logic [0:0]  COAL_vld,
    input logic [11:0] COAL_lmsk,
    input logic [31:0] COAL_data   [0:11],
    input logic [3:0]  COAL_addrlo [0:11],
    input logic [0:0]  COAL_last,
    input logic [2:0]  COAL_op,
    input logic [4:0]  COAL_PACK,
    input logic [5:0]  COAL_rd,
    input logic [1:0]  COAL_slot

);

    //So i had two main ideas: that looks sick btw
            //- Fixed size slots, one slot is 32bit words * 32[PACKs], who's amount increases whenever SAM requests more
           //storage space its kinda like a stack and a heap situtaion. E.g. SAM requests to store 1word for the first PACK
          //And storage from the bottom increases by 32*32 where each 32bit word is
         //dedicated for its PACK, that part is called a private bc each PACK can only access it's own data.
        //And whatever left at the top is shared, anyone can access it, its like a heap.
       //So its main drawback is that if only minority of PACKs need much more
      //space than others, honestly it just wasted alot of space. However any
     //part can be accessed freely, which is important i think, im actually
    //doing it blindly idk what would my kernels possibly need.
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

    //8BRAM36s so each lane can read independently
    (* ram_style = "block" *) logic [31:0][31:0] ARNA [0:15];

    always_comb begin
        if (COAL_vld) begin
            if (mem_op[0]) begin //one bit diff is all it takes, thats stack
                
            end else begin //thats heap

            end
        end
    end



endmodule
