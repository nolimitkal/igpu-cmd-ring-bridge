# igpu-cmd-ring-bridge

A minimal model of how a CPU graphics driver sends commands to an integrated GPU over unified memory: a command ring buffer in shared RAM plus an MMIO doorbell. The GPU side is Verilog RTL, the driver side is C.

## How it works

```
 CPU (driver)                 System RAM                GPU (cmd_processor)
 1. write packets  ---------> ring[0..15]
 2. memory barrier
 3. write TAIL     ------------ MMIO doorbell --------> sees HEAD != TAIL
                              ring[HEAD]     ---------> 4. fetch, decode, execute
 5. read HEAD      <----------- MMIO register <-------- advance HEAD
```

- `TAIL` is owned by the CPU: where the next command will be written.
- `HEAD` is owned by the GPU: advances after a packet has finished executing.
- `HEAD == TAIL` means empty. One slot stays unused so full and empty differ.
- Pointers count 32-bit dwords, not bytes.

## Packet format

Header dword: `[31:24]` opcode, `[23:16]` payload dword count, `[15:0]` zero.

| Command      | Header       | Payload                   |
|--------------|--------------|---------------------------|
| `NOP`        | `0x00000000` | none                      |
| `DRAW_PIXEL` | `0x01020000` | `{y,x}`, color            |
| `FILL_RECT`  | `0x02030000` | `{y,x}`, `{h,w}`, color   |

## Register map

| Offset | Name     | Access     | Meaning                       |
|--------|----------|------------|-------------------------------|
| `0x0`  | `HEAD`   | read only  | Last fully executed position  |
| `0x4`  | `TAIL`   | read/write | Doorbell                      |
| `0x8`  | `STATUS` | read only  | bit 0 `busy`, bit 1 `error`   |

An unknown opcode or wrong payload length sets `error` and halts the processor until reset.

## Files

- `cmd_processor.v`: command processor RTL with a memory read port and a valid/ready pixel port
- `tb_cmd_processor.v`: self-checking testbench that models the driver, RAM and an 8x8 framebuffer
- `mock_drm_submit.c`: user-space model of a driver submit path, with its own stand-in GPU function

## Build and run

Requires Icarus Verilog and GCC.

```bash
# RTL simulation
iverilog -g2001 -Wall -o sim cmd_processor.v tb_cmd_processor.v && vvp sim

# Driver model
gcc -std=c11 -Wall -Wextra -O2 mock_drm_submit.c -o mock_drm_submit && ./mock_drm_submit
```

The testbench prints `PASS: all checks` on success. It covers no execution before the doorbell, pixel output for the three commands, ring wraparound and an illegal opcode.

## Limitations

- The C program and the RTL run separately. They share the packet format, not memory.
- The C11 release fence stands in for kernel ordering primitives; it does not order real MMIO.
- Completion is observed through `HEAD`. There are no fences or interrupts.

## Next steps

- Export the ring from C to a hex file and load it in the testbench with `$readmemh`
- Add a `FENCE` packet that writes a sequence number to memory